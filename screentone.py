"""Generate a transparent screentone layer from a Clip Studio Paint PSD."""

import argparse
from base64 import b64decode, b64encode
import hashlib
from io import BytesIO
import json
import math
import re
from pathlib import Path
import tempfile

from PIL import Image, ImageChops, ImageDraw, ImageOps


DEFAULT_LIBRARY_PATH = Path(__file__).with_name("default.tones.json")
TONE_PATTERNS = ("round-dot", "line", "square-dot", "diamond-dot")


def validate_tone_library(library):
    if not isinstance(library, dict) or type(library.get("version")) is not int or library["version"] != 1:
        raise ValueError("Unsupported tone definition version.")
    name = library.get("name")
    tones = library.get("tones")
    if not isinstance(name, str) or not name.strip() or not isinstance(tones, list) or not tones:
        raise ValueError("A tone definition needs a name and at least one tone.")

    ids, numbers = set(), set()
    for tone in tones:
        if not isinstance(tone, dict):
            raise ValueError("Invalid tone definition.")
        key = tone.get("id")
        number = tone.get("number")
        label = tone.get("label")
        color = tone.get("color")
        if not isinstance(key, str) or not re.fullmatch(r"[a-z0-9-]+", key) or key in ids:
            raise ValueError(f"Invalid or duplicate tone ID: {key}")
        if type(number) is not int or not 1 <= number <= 999 or number in numbers:
            raise ValueError(f"Invalid or duplicate tone number: {number}")
        if not isinstance(label, str) or not label.strip():
            raise ValueError(f"Tone {number} needs a label.")
        if not isinstance(color, str) or not re.fullmatch(r"#[0-9a-fA-F]{6}", color):
            raise ValueError(f"Tone {number} needs a color in #RRGGBB format.")
        if tone.get("pattern") not in TONE_PATTERNS:
            raise ValueError(f'Tone {number}: choose a pattern from {", ".join(TONE_PATTERNS)}.')
        density, lpi, angle = (tone.get(field) for field in ("density", "lpi", "angle"))
        if any(type(value) not in (int, float) or not math.isfinite(value) for value in (density, lpi, angle)):
            raise ValueError(f"Tone {number} needs finite density, LPI and angle values.")
        if not 0 < density <= 0.5 or lpi <= 0 or not 0 <= angle < 180:
            raise ValueError(f"Tone {number}: use density in (0, 0.5], positive LPI and angle in [0, 180).")
        ids.add(key)
        numbers.add(number)
    default = library.get("defaultToneId")
    if not isinstance(default, str) or default not in ids:
        raise ValueError("Choose a default tone from the definition.")
    return library


def load_tone_library(path=DEFAULT_LIBRARY_PATH):
    return validate_tone_library(json.loads(path.read_text(encoding="utf-8")))


def tone_period(dpi, tone):
    try:
        return dot_period(dpi, tone["lpi"])
    except ValueError as error:
        raise ValueError(f'{tone["number"]}. {tone["label"]}: {error}') from error


def parse_seed(value):
    try:
        x, y = value.split(",")
        return int(x), int(y)
    except ValueError as error:
        raise argparse.ArgumentTypeError("use X,Y in original canvas pixels") from error


def load_line_art(path, dpi_override):
    with Image.open(path, formats=["PSD"]) as source:
        resolution = next((data for code, _, data in source.resources if code == 1005), b"")
        if dpi_override is None:
            if len(resolution) != 16:
                raise ValueError("PSD resolution is missing; supply --dpi")
            dpi = int.from_bytes(resolution[:4], "big") / 65536
            dpi_y = int.from_bytes(resolution[8:12], "big") / 65536
            if dpi != dpi_y:
                raise ValueError("PSD must use the same horizontal and vertical DPI")
        else:
            dpi = dpi_override
        artwork = source.convert("RGBA")

    paper = Image.new("RGBA", artwork.size, "white")
    return Image.alpha_composite(paper, artwork).convert("L"), dpi


def flood_mask(image, seeds):
    regions = image.point(lambda value: 128 if value else 0)
    for x, y in seeds:
        if not (0 <= x < image.width and 0 <= y < image.height):
            raise ValueError(f"seed {x},{y} is outside the canvas")
        if regions.getpixel((x, y)) == 0:
            raise ValueError(f"seed {x},{y} is on a line")
        ImageDraw.floodfill(regions, (x, y), 255)
    return regions.point(lambda value: 255 if value == 255 else 0)


def selection_issue(mask):
    bounds = mask.getbbox()
    if bounds is None:
        return "Select at least one region."
    left, top, right, bottom = bounds
    if left == 0 or top == 0 or right == mask.width or bottom == mask.height:
        return "selected region reaches the canvas edge; check for gaps"
    if mask.histogram()[255] > mask.width * mask.height / 4:
        return "selection exceeds a quarter of the canvas; check for leaks"
    return None


def select_regions(line_art, seeds, threshold):
    mask = flood_mask(line_art.point(lambda value: 255 if value >= threshold else 0), seeds)
    issue = selection_issue(mask)
    if issue:
        raise ValueError(issue)
    return mask


def expand_axis(image, radius, horizontal):
    covered = 0
    while covered < radius:
        step = min(radius - covered, 2 * covered + 1)
        x, y = (step, 0) if horizontal else (0, step)
        first = image.transform(image.size, Image.Transform.AFFINE, (1, 0, x, 0, 1, y))
        second = image.transform(image.size, Image.Transform.AFFINE, (1, 0, -x, 0, 1, -y))
        image = ImageChops.lighter(image, ImageChops.lighter(first, second))
        covered += step
    return image


def expand_disk(image, radius):
    # The raster disk is the union of centered rectangles, one per distinct half-width.
    rectangles = {}
    for y in range(radius + 1):
        rectangles[math.isqrt(radius * radius - y * y)] = y
    expanded = Image.new("L", image.size)
    for x, y in rectangles.items():
        rectangle = expand_axis(expand_axis(image, x, True), y, False)
        expanded = ImageChops.lighter(expanded, rectangle)
    return expanded


def extraction_settings(data):
    if not isinstance(data, dict):
        raise ValueError("Missing extraction settings.")
    method = data.get("method")
    threshold = data.get("threshold")
    radius = data.get("radius")
    if method not in ("flood", "trapped-ball") or type(threshold) is not int or not 1 <= threshold <= 255:
        raise ValueError("Choose a valid extraction method and threshold (1–255).")
    if type(radius) is not int or not 1 <= radius <= 32:
        raise ValueError("Ball radius must be 1–32 original pixels.")
    return {"method": method, "threshold": threshold, "radius": radius}


def extract_candidate(line_art, seed, settings):
    settings = extraction_settings(settings)
    free = line_art.point(lambda value: 255 if value >= settings["threshold"] else 0)
    if settings["method"] == "flood":
        return flood_mask(free, [seed])
    x, y = seed
    if not (0 <= x < free.width and 0 <= y < free.height) or not free.getpixel((x, y)):
        raise ValueError("Click a point inside the target region.")
    radius = settings["radius"]
    padded = ImageOps.expand(free, border=radius)
    centers = ImageOps.invert(expand_disk(ImageOps.invert(padded), radius))
    centers = centers.crop((radius, radius, radius + free.width, radius + free.height))
    options = (
        ((cx - x) ** 2 + (cy - y) ** 2, cx, cy)
        for cy in range(max(0, y - radius), min(free.height, y + radius + 1))
        for cx in range(max(0, x - radius), min(free.width, x + radius + 1))
        if (cx - x) ** 2 + (cy - y) ** 2 <= radius ** 2 and centers.getpixel((cx, cy))
    )
    center = min(options, default=None)
    if center is None:
        raise ValueError("The ball does not fit at this point. Reduce its radius or move the seed.")
    return ImageChops.multiply(expand_disk(flood_mask(centers, [center[1:]]), radius), free)


def encode_mask(mask):
    box = mask.getbbox()
    buffer = BytesIO()
    mask.crop(box).convert("1").save(buffer, format="PNG")
    return {"bounds": box, "png": b64encode(buffer.getvalue()).decode("ascii")}


def decode_mask(asset, size, seed):
    if not isinstance(asset, dict):
        raise ValueError("Missing saved mask.")
    box = asset.get("bounds")
    png = asset.get("png")
    if (not isinstance(box, list) or len(box) != 4 or any(type(v) is not int for v in box)
            or not isinstance(png, str)):
        raise ValueError("Invalid saved mask.")
    left, top, right, bottom = box
    if not (0 <= left <= seed[0] < right <= size[0] and 0 <= top <= seed[1] < bottom <= size[1]):
        raise ValueError("Saved mask bounds do not match the canvas or seed.")
    try:
        with Image.open(BytesIO(b64decode(png, validate=True)), formats=["PNG"]) as image:
            if image.size != (right - left, bottom - top) or image.mode != "1":
                raise ValueError("Saved mask must be a 1-bit PNG matching its bounds.")
            cropped = image.convert("L")
    except OSError as error:
        raise ValueError("Invalid saved mask PNG.") from error
    if cropped.getbbox() != (0, 0, cropped.width, cropped.height) or not cropped.getpixel((seed[0]-left, seed[1]-top)):
        raise ValueError("Saved mask does not contain its seed.")
    mask = Image.new("L", size)
    mask.paste(cropped, (left, top))
    return mask


def region_source(path, line_art):
    with path.open("rb") as source:
        digest = hashlib.file_digest(source, "sha256").hexdigest()
    return {"sha256": digest, "width": line_art.width, "height": line_art.height}


def read_regions(data, source):
    if not isinstance(data, dict) or type(data.get("version")) is not int or data["version"] not in (1, 2, 3):
        raise ValueError("Unsupported region file format.")
    if data.get("source") != source:
        raise ValueError("This region file belongs to a different PSD.")
    seeds = data.get("seeds")
    if not isinstance(seeds, list) or any(
        not isinstance(seed, list) or len(seed) != 2
        or any(type(coordinate) is not int for coordinate in seed)
        for seed in seeds
    ):
        raise ValueError("Invalid region coordinates.")
    threshold = data.get("threshold")
    if type(threshold) is not int or not 1 <= threshold <= 255:
        raise ValueError("The line threshold must be between 1 and 255.")
    library = load_tone_library() if data["version"] == 1 else validate_tone_library(data.get("library"))
    presets = {tone["id"]: tone for tone in library["tones"]}
    tones = data.get("tones")
    if not isinstance(tones, list) or len(tones) != len(seeds) or any(
        not isinstance(tone, str) or tone not in presets for tone in tones
    ):
        raise ValueError("Choose a supported tone for every region.")
    selections = data.get("selections") if data["version"] == 3 else [None] * len(seeds)
    if not isinstance(selections, list) or len(selections) != len(seeds):
        raise ValueError("Saved selections do not match the regions.")
    return seeds, threshold, tones, presets, selections


def render_tone(mask, period, density, angle, *, pattern="round-dot", require_ink=True):
    # The lattice cell has unit area. Each limit gives the requested black area.
    if pattern == "round-dot":
        radius_squared = density / math.pi
        def contains(u, v):
            return u ** 2 + v ** 2 <= radius_squared
    elif pattern == "line":
        half_width = density / 2
        def contains(u, v):
            return abs(v) <= half_width
    elif pattern == "square-dot":
        half_side = math.sqrt(density) / 2
        def contains(u, v):
            return max(abs(u), abs(v)) <= half_side
    elif pattern == "diamond-dot":
        half_diagonal = math.sqrt(density / 2)
        def contains(u, v):
            return abs(u) + abs(v) <= half_diagonal
    else:
        raise ValueError(f"Unsupported tone pattern: {pattern}")
    sine = math.sin(math.radians(angle)) / period
    cosine = 0 if angle == 90 and pattern != "round-dot" else math.cos(math.radians(angle)) / period
    left, top, right, bottom = mask.getbbox()
    ink = Image.new("L", mask.size)
    pixels = ink.load()
    for y in range(top, bottom):
        for x in range(left, right):
            u = (x + 0.5) * cosine + (y + 0.5) * sine
            v = (y + 0.5) * cosine - (x + 0.5) * sine
            if contains(u - round(u), v - round(v)):
                pixels[x, y] = 255

    alpha = ImageChops.multiply(ink, mask)
    if require_ink and alpha.getbbox() is None:
        raise ValueError("the tone has no black pixels in the selected region")
    tone = Image.new("RGBA", mask.size)
    tone.putalpha(alpha)
    return tone


def render_regions(line_art, dpi, data, source, on_region=None):
    seeds, threshold, tones, presets, selections = read_regions(data, source)
    occupied = Image.new("L", line_art.size)
    alpha = occupied.copy()
    for index, (seed, tone, selection) in enumerate(zip(seeds, tones, selections), start=1):
        if selection is None:
            if data["version"] == 3 and on_region is None:
                raise ValueError("A finalized region is missing its saved mask.")
            settings = {"method": "flood", "threshold": threshold, "radius": 3}
            mask = select_regions(line_art, [seed], threshold)
            asset = encode_mask(mask) if on_region else None
        else:
            if not isinstance(selection, dict):
                raise ValueError("Invalid saved selection.")
            settings = extraction_settings(selection.get("settings"))
            asset = selection.get("mask")
            mask = decode_mask(asset, line_art.size, seed)
            issue = selection_issue(mask)
            if issue:
                raise ValueError(issue)
        if ImageChops.multiply(occupied, mask).getbbox():
            raise ValueError("This region is already selected.")
        preset = presets[tone]
        period = tone_period(dpi, preset)
        layer = render_tone(mask, period, preset["density"], preset["angle"], pattern=preset["pattern"])
        alpha = ImageChops.lighter(alpha, layer.getchannel("A"))
        occupied = ImageChops.lighter(occupied, mask)
        if on_region is not None:
            on_region(index, preset, mask, {"settings": settings, "mask": asset})

    result = Image.new("RGBA", line_art.size)
    result.putalpha(alpha)
    return occupied, result


def dot_period(dpi, lpi):
    period = dpi / lpi
    if not math.isfinite(period) or period < 4:
        raise ValueError("Pattern spacing must be at least 4 pixels; choose a lower LPI.")
    return period


def write_png(tone, dpi, output):
    with tempfile.TemporaryDirectory(dir=output.parent) as directory:
        png = Path(directory) / "tone.png"
        tone.save(png, dpi=(dpi, dpi))
        png.replace(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path, help="PSD saved from Clip Studio Paint")
    parser.add_argument("output", type=Path, help="transparent output PNG")
    selection = parser.add_mutually_exclusive_group(required=True)
    selection.add_argument("--seed", type=parse_seed, action="append",
                           help="pixel X,Y inside an enclosed region (repeatable)")
    selection.add_argument("--regions", type=Path, help="region JSON saved by the editor")
    parser.add_argument("--tone-library", type=Path, help="definition to use with --seed")
    parser.add_argument("--tone-id", help="tone ID to use with --seed (defaults to the library default)")
    parser.add_argument("--lpi", type=float)
    parser.add_argument("--density", type=float, help="fraction from 0 to 0.5")
    parser.add_argument("--angle", type=float)
    parser.add_argument("--threshold", type=int, help="line cutoff from 1 to 255 (default: 220 for --seed)")
    parser.add_argument("--dpi", type=float, help="override the input resolution")
    args = parser.parse_args()
    if args.input.suffix.lower() != ".psd" or args.output.suffix.lower() != ".png":
        parser.error("use PSD input and PNG output; first save the .clip as a PSD in Clip Studio Paint")
    overrides = (args.lpi, args.density, args.angle)
    if args.regions and any(setting is not None for setting in
                            (*overrides, args.threshold, args.dpi, args.tone_library, args.tone_id)):
        parser.error("--regions uses the saved region and tone settings")
    if (args.tone_library or args.tone_id) and any(value is not None for value in overrides):
        parser.error("a library tone cannot be combined with manual tone parameters")
    if args.threshold is not None and not 1 <= args.threshold <= 255:
        parser.error("--threshold must be between 1 and 255")

    try:
        line_art, dpi = load_line_art(args.input, args.dpi)
        if not math.isfinite(dpi) or not 0 < dpi <= 65535:
            raise ValueError("DPI must be positive and fit the PSD resolution field")
        if args.regions:
            data = json.loads(args.regions.read_text(encoding="utf-8"))
            source = region_source(args.input, line_art)
            _, tone = render_regions(line_art, dpi, data, source)
            if tone.getbbox() is None:
                raise ValueError("Select at least one region.")
        else:
            library = load_tone_library(args.tone_library or DEFAULT_LIBRARY_PATH)
            tone_id = args.tone_id if args.tone_id is not None else library["defaultToneId"]
            settings = next((tone for tone in library["tones"] if tone["id"] == tone_id), None)
            if settings is None:
                raise ValueError(f"Unknown tone ID: {tone_id}")
            lpi, density, angle = (settings[field] if value is None else value
                                   for field, value in zip(("lpi", "density", "angle"), overrides))
            if not math.isfinite(lpi) or lpi <= 0 or not 0 < density <= 0.5 or not math.isfinite(angle):
                raise ValueError("Use a positive finite LPI, density in (0, 0.5] and finite angle.")
            mask = select_regions(line_art, args.seed, args.threshold or 220)
            tone = render_tone(mask, dot_period(dpi, lpi), density, angle, pattern=settings["pattern"])
        write_png(tone, dpi, args.output)
    except (OSError, ValueError) as error:
        parser.exit(1, f"{parser.prog}: {error}\n")

    print(f"{args.output}: {tone.width} × {tone.height} px, {dpi:g} dpi")


if __name__ == "__main__":
    main()
