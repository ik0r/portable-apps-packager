#!/usr/bin/env python3
"""Generate uniform PortableApps-style splash images for every configured app.

Output: apps/<id>/resources/splash.jpg (416x249 JPEG).
The build script copies this file to App\\AppInfo\\Launcher\\splash.jpg.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parent.parent
APPS_DIR = ROOT / "apps"
TEMPLATE_SPLASH = (
    ROOT / "src" / "tools" / "template" / "AppNamePortable" / "App" / "AppInfo" / "Launcher" / "Splash.jpg"
)

WIDTH, HEIGHT = 416, 249
BAR_TOP = 205
ICON_BOX = 128
TEXT_X = 196
TEXT_RIGHT = 402


def font_path(bold: bool) -> Path:
    candidates = (
        ["C:/Windows/Fonts/seguisb.ttf", "C:/Windows/Fonts/arialbd.ttf"]
        if bold
        else ["C:/Windows/Fonts/segoeui.ttf", "C:/Windows/Fonts/arial.ttf"]
    )
    for candidate in candidates:
        path = Path(candidate)
        if path.exists():
            return path
    raise FileNotFoundError("No suitable Windows font found")


def load_font(size: int, bold: bool) -> ImageFont.FreeTypeFont:
    return ImageFont.truetype(str(font_path(bold)), size)


def background() -> Image.Image:
    pixels = bytearray()
    for y in range(HEIGHT):
        for x in range(WIDTH):
            value = 255 - int(45 * (0.35 * x / (WIDTH - 1) + 0.65 * y / (BAR_TOP - 1)))
            pixels.extend((value, value, value))
    return Image.frombytes("RGB", (WIDTH, HEIGHT), bytes(pixels))


def fit_font(draw: ImageDraw.ImageDraw, text: str, size: int, bold: bool, max_width: int):
    while size > 12:
        candidate = load_font(size, bold)
        left, _, right, _ = draw.textbbox((0, 0), text, font=candidate)
        if right - left <= max_width:
            return candidate
        size -= 1
    return load_font(size, bold)


def make_splash(app_dir: Path, app_id: str, name: str) -> Path:
    base_name = name[: -len(" Portable")] if name.endswith(" Portable") else name

    image = background()
    draw = ImageDraw.Draw(image)

    icon_path = app_dir / "icons" / "appicon_128.png"
    if icon_path.exists():
        icon = Image.open(icon_path).convert("RGBA")
        if icon.size != (ICON_BOX, ICON_BOX):
            icon = icon.resize((ICON_BOX, ICON_BOX), Image.Resampling.LANCZOS)
        image.paste(icon, (42, 42), icon)

    name_font = fit_font(draw, base_name, 30, True, TEXT_RIGHT - TEXT_X)
    draw.text((TEXT_X, 68), base_name, font=name_font, fill=(60, 52, 137))
    draw.text((TEXT_X, 108), "Portable", font=load_font(27, False), fill=(95, 94, 90))

    draw.rectangle((0, BAR_TOP - 2, WIDTH, BAR_TOP), fill=(179, 32, 36))
    draw.rectangle((0, BAR_TOP, WIDTH, HEIGHT), fill=(28, 28, 28))

    if TEMPLATE_SPLASH.exists():
        template = Image.open(TEMPLATE_SPLASH).convert("RGB")
        logo = template.crop((8, 206, 58, 247))
        image.paste(logo, (8, 206))

    url = f"PortableApps.com/go/{app_id}"
    draw.text((64, 218), url, font=load_font(13, False), fill=(232, 232, 232))

    output_dir = app_dir / "resources"
    output_dir.mkdir(parents=True, exist_ok=True)
    output = output_dir / "splash.jpg"
    image.save(output, "JPEG", quality=92, subsampling=0, optimize=True)
    return output


def main() -> int:
    made = 0
    for app_dir in sorted(APPS_DIR.iterdir()):
        if not app_dir.is_dir() or app_dir.name == "_template":
            continue
        config_path = app_dir / "config.json"
        if not config_path.exists():
            continue
        config = json.loads(config_path.read_text(encoding="utf-8"))
        output = make_splash(app_dir, config["Id"], config["Name"])
        print(output.relative_to(ROOT))
        made += 1
    print(f"Generated {made} splash images")
    return 0


if __name__ == "__main__":
    sys.exit(main())
