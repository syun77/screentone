"""Expose a session of the native editor over MCP stdio."""

import argparse
import json
from pathlib import Path
import select
import subprocess
import sys
import time


PROTOCOL = "2025-06-18"
EMPTY_SCHEMA = {"type": "object", "additionalProperties": False}
COORDINATE = {"type": "integer", "minimum": 0}
CANDIDATE = {
    "type": "object",
    "properties": {"x": COORDINATE, "y": COORDINATE,
                   "toneNumber": {"type": "integer", "minimum": 1}},
    "required": ["x", "y", "toneNumber"],
    "additionalProperties": False,
}
TOOLS = [
    {"name": "get_state", "description": "Read the live editor's tone legend and candidate regions.",
     "inputSchema": EMPTY_SCHEMA},
    {"name": "get_preview", "description": "Get the original PSD preview PNG and live editor state. "
     "Use original image pixel coordinates from the upper left to propose regions.",
     "inputSchema": EMPTY_SCHEMA},
    {"name": "set_regions", "description": "Replace all preview candidates using coordinates and "
     "tone numbers. Read the current revision with get_state before editing.",
     "inputSchema": {**EMPTY_SCHEMA, "properties": {
         "revision": COORDINATE,
         "candidates": {"type": "array", "items": CANDIDATE},
     }, "required": ["revision", "candidates"]}},
    {"name": "set_display", "description": "Switch the native canvas between numbered regions, "
     "rendered tones, and original artwork.",
     "inputSchema": {**EMPTY_SCHEMA, "properties": {
         "display": {"enum": ["regions", "tone", "original"]},
     }, "required": ["display"]}},
]


class EditorSession:
    def __init__(self, executable, source):
        self.command = [str(executable), "--mcp"]
        if source:
            self.command.append(str(source))
        self.process = None

    def exchange(self, command, deadline):
        process = self.process
        process.stdin.write(json.dumps(command).encode() + b"\n")
        process.stdin.flush()
        ready, _, _ = select.select([process.stdout], [], [], max(0, deadline - time.monotonic()))
        if not ready:
            self.close()
            raise ValueError("The native editor did not respond before the deadline.")
        line = process.stdout.readline()
        if not line:
            raise ValueError("The native editor closed the session.")
        return json.loads(line)

    def call(self, name, arguments):
        deadline = time.monotonic() + 60
        if self.process is None or self.process.poll() is not None:
            self.close()
            self.process = subprocess.Popen(self.command, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            while True:
                state = self.exchange({"name": "get_state"}, deadline)["state"]
                if not state["busy"]:
                    break
                time.sleep(0.05)

        reply = self.exchange({**arguments, "name": name}, deadline)
        if "error" in reply:
            raise ValueError(reply["error"])
        state = reply["state"]
        output = {"content": [{"type": "text", "text": json.dumps(state, ensure_ascii=False)}],
                  "structuredContent": state}
        if "image" in reply:
            output["content"].append({"type": "image", "mimeType": "image/png", "data": reply["image"]})
        return output

    def close(self):
        if self.process is None:
            return
        self.process.stdin.close()
        try:
            self.process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.process.terminate()
            self.process.wait()
        self.process.stdout.close()
        self.process = None


def handle(request, session):
    if not isinstance(request, dict) or request.get("jsonrpc") != "2.0":
        return {"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "Invalid Request"}}
    if "id" not in request:
        return None
    response = {"jsonrpc": "2.0", "id": request["id"]}
    match request.get("method"):
        case "initialize":
            response["result"] = {"protocolVersion": PROTOCOL, "capabilities": {"tools": {}},
                                  "serverInfo": {"name": "screentone", "version": "1.0.0"}}
        case "ping":
            response["result"] = {}
        case "tools/list":
            response["result"] = {"tools": TOOLS}
        case "tools/call":
            params = request.get("params")
            if not isinstance(params, dict) or not isinstance(params.get("arguments", {}), dict):
                response["error"] = {"code": -32602, "message": "Invalid tool parameters"}
                return response
            name = params.get("name")
            if not any(tool["name"] == name for tool in TOOLS):
                response["error"] = {"code": -32602, "message": "Unknown tool"}
                return response
            try:
                response["result"] = session.call(name, params.get("arguments", {}))
            except (OSError, ValueError) as error:
                response["result"] = {"isError": True, "content": [{"type": "text", "text": str(error)}]}
        case _:
            response["error"] = {"code": -32601, "message": "Method not found"}
    return response


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    default_app = Path(__file__).resolve().parent / "build" / "Screentone.app"
    parser.add_argument("--app", type=Path, default=default_app)
    parser.add_argument("--psd", type=Path, help="initial PSD to open in the native editor")
    args = parser.parse_args()
    executable = args.app.resolve() / "Contents" / "MacOS" / "Screentone"
    source = args.psd.resolve() if args.psd else None
    session = EditorSession(executable, source)
    try:
        for line in sys.stdin:
            try:
                response = handle(json.loads(line), session)
            except json.JSONDecodeError:
                response = {"jsonrpc": "2.0", "id": None,
                            "error": {"code": -32700, "message": "Parse error"}}
            if response is not None:
                print(json.dumps(response, ensure_ascii=False), flush=True)
    finally:
        session.close()


if __name__ == "__main__":
    main()
