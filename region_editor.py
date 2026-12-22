"""Render editor assets for the native AppKit application."""

import argparse
import json
from pathlib import Path

from PIL import Image, ImageChops, ImageColor, ImageFilter, ImageOps

from screentone import (
    encode_mask, extract_candidate, load_line_art, load_tone_library, region_source, render_regions,
    render_tone, selection_issue,
    tone_period, write_png,
)


def write_hover(line_art, output, x, y, method, threshold, radius, stroke):
    settings = {"method": method, "threshold": int(threshold), "radius": int(radius)}
    try:
        mask = extract_candidate(line_art, (int(x), int(y)), settings)
    except ValueError as error:
        (output / "issue.json").write_text(json.dumps(str(error)), encoding="utf-8")
        return
    issue = selection_issue(mask)
    if issue:
        (output / "issue.json").write_text(json.dumps(issue), encoding="utf-8")
    asset = encode_mask(mask)
    box = asset["bounds"]
    (output / "selection.json").write_text(json.dumps({"settings": settings, "mask": asset}), encoding="utf-8")
    stroke = int(stroke)
    mask = mask.crop(box)
    # Pad with clear pixels so contours touching the cropped frame remain visible.
    padded = ImageOps.expand(mask, border=stroke)
    interior = padded.filter(ImageFilter.MinFilter(2 * stroke + 1))
    outline = ImageChops.subtract(padded, interior)
    outline = outline.crop((stroke, stroke, stroke + mask.width, stroke + mask.height))
    ink = Image.new("RGBA", mask.size, "#F02531")
    ink.putalpha(outline)
    ink.save(output / "hover.png")
    (output / "hover.raw").write_bytes(mask.tobytes())


def write_samples(library, dpi, output):
    issues = {}
    sample_mask = Image.new("L", (240, 70), 255)
    for preset in library["tones"]:
        key = preset["id"]
        try:
            period = tone_period(dpi, preset)
        except ValueError as error:
            issues[key] = str(error)
            continue
        sample = render_tone(sample_mask, period, preset["density"], preset["angle"],
                             pattern=preset["pattern"], require_ink=False)
        paper = Image.new("RGBA", sample.size, "white")
        Image.alpha_composite(paper, sample).save(output / f"sample-{key}.png")
    (output / "issues.json").write_text(json.dumps(issues), encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path, help="temporary directory owned by the editor")
    request = parser.add_mutually_exclusive_group()
    request.add_argument("--library", type=float, metavar="DPI", help="validate a tone file and render samples")
    request.add_argument("--regions", type=Path, help="assignments to preview")
    request.add_argument("--hover", nargs=6, metavar=("X", "Y", "METHOD", "THRESHOLD", "RADIUS", "STROKE"))
    args = parser.parse_args()

    try:
        if args.library is not None:
            write_samples(load_tone_library(args.source), args.library, args.output)
            return
        line_art, dpi = load_line_art(args.source, dpi_override=None)
        if args.hover is not None:
            write_hover(line_art, args.output, *args.hover)
            return
        source = region_source(args.source, line_art)
        if args.regions is None:
            library = load_tone_library()
            regions = {"version": 3, "source": source, "threshold": 220, "seeds": [], "selections": [],
                       "tones": [], "library": library}
            (args.output / "page.json").write_text(json.dumps({"regions": regions, "dpi": dpi}), encoding="utf-8")
            line_art.save(args.output / "artwork.png")
            write_samples(library, dpi, args.output)
        else:
            document = json.loads(args.regions.read_text(encoding="utf-8"))
            owners = Image.new("I", line_art.size)
            bounds = {}
            selections = []

            def record_region(index, preset, mask, selection):
                selections.append(selection)
                owners.paste(index, mask=mask)
                box = mask.getbbox()
                bounds[index] = box
                alpha = mask.crop(box).point(lambda value: 115 if value else 0)
                color = ImageColor.getrgb(preset["color"])
                overlay = Image.new("RGBA", alpha.size, color)
                overlay.putalpha(alpha)
                overlay.save(args.output / f"overlay-{index}.png")

            mask, tone = render_regions(line_art, dpi, document, source, record_region)
            (args.output / "owners.raw").write_bytes(owners.tobytes())
            (args.output / "overlays.json").write_text(json.dumps(bounds), encoding="utf-8")
            (args.output / "selections.json").write_text(json.dumps(selections), encoding="utf-8")
            write_png(tone, dpi, args.output / "tone.png")
            (args.output / "pixels.json").write_text(str(mask.histogram()[255]), encoding="utf-8")
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
