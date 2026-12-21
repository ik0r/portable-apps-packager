#!/usr/bin/env python3
"""Generate PortableApps-style splash images (416x249 JPEG) for every app.

Left/right layout (matching the Obsidian Portable splash style):
  left  = app icon + app name
  right = PortableApps platform logo (arrow + 3 small icons) + "Portable"

Design details:
  - Base image is the official PortableApps.com template splash, so the
    four white borders (x=1..7 / 408..414, y=1..7 / 241..247) and the
    outer gray line stay byte-for-byte authentic.
  - Only the content area (x=8..407, y=8..240) is overwritten: the
    template's "Development Test" text, top logo and bottom link bar are
    replaced by a clean white->grey gradient.
  - The gradient is drawn in code (white through the upper-middle, grey
    transition in the lower-middle) instead of inheriting the template's
    gradient, because the template turns grey too early near the top.
  - The right-hand platform logo is a transparent PNG extracted from the
    official template and stored in scripts/assets/paf_logo.png, so the
    generator is fully self-contained (no dependency on any installed app).
  - No bottom URL bar.
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parent.parent
APPS_DIR = ROOT / "apps"
TEMPLATE = ROOT / "src" / "tools" / "template" / "AppNamePortable" / "App" / "AppInfo" / "Launcher" / "Splash.jpg"
LOGO = ROOT / "scripts" / "assets" / "paf_logo.png"
SAMPLE_DIR = ROOT.parent / "downloads"

WIDTH, HEIGHT = 416, 249
CONTENT_L, CONTENT_R = 8, 407      # content area x range (borders excluded)
CONTENT_T, CONTENT_B = 8, 240      # content area y range (borders excluded)
# Gradient control points: (y, grey level). White holds through the upper
# middle; the white->grey transition sits in the lower middle (y~120-180).
GRADIENT = [
    (8, 255), (15, 254), (40, 253), (80, 251), (110, 248),
    (130, 239), (150, 229), (175, 219), (200, 213), (240, 208),
]
DIAG_LEFT, DIAG_RIGHT = 2, -4       # subtle left-bright / right-dark diagonal

ICON_BOX = 112
LEFT_CX = 104                       # center x of the left icon+name group
ICON_Y = 50
NAME_Y = 178
LOGO_X, LOGO_Y = 250, 47            # top-left of the right platform logo
RIGHT_TEXT_CENTER = LOGO_X + 58.5   # centered on the logo artwork
RIGHT_TEXT_Y = 178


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


def load_font(size: int, bold: bool = False) -> ImageFont.FreeTypeFont:
    return ImageFont.truetype(str(font_path(bold)), size)


def gradient_at(y: int) -> float:
    if y <= GRADIENT[0][0]:
        return GRADIENT[0][1]
    for i in range(1, len(GRADIENT)):
        if y <= GRADIENT[i][0]:
            y0, v0 = GRADIENT[i - 1]
            y1, v1 = GRADIENT[i]
            return v0 + (v1 - v0) * (y - y0) / (y1 - y0)
    return GRADIENT[-1][1]


def make_background() -> Image.Image:
    """Official template with the content area replaced by a clean gradient."""
    image = Image.open(TEMPLATE).convert("RGB")
    px = image.load()
    span = CONTENT_R - CONTENT_L
    for y in range(CONTENT_T, CONTENT_B + 1):
        base = gradient_at(y)
        for x in range(CONTENT_L, CONTENT_R + 1):
            offset = DIAG_LEFT + (DIAG_RIGHT - DIAG_LEFT) * (x - CONTENT_L) / span
            v = max(0, min(255, int(base + offset)))
            px[x, y] = (v, v, v)
    return image


def centered_text(draw: ImageDraw.ImageDraw, text: str, center_x: float, y: int,
                  font: ImageFont.FreeTypeFont, fill: tuple[int, int, int]) -> None:
    left, _, right, _ = draw.textbbox((0, 0), text, font=font)
    draw.text((center_x - (right - left) / 2, y), text, font=font, fill=fill)


def fit_font(draw: ImageDraw.ImageDraw, text: str, size: int, bold: bool,
             max_width: int) -> ImageFont.FreeTypeFont:
    while size > 12:
        candidate = load_font(size, bold)
        left, _, right, _ = draw.textbbox((0, 0), text, font=candidate)
        if right - left <= max_width:
            return candidate
        size -= 1
    return load_font(size, bold)


def make_splash(app_dir: Path, app_id: str, name: str, destination: Path | None = None) -> Path:
    base_name = name[: -len(" Portable")] if name.endswith(" Portable") else name

    image = make_background()

    # Right platform logo (transparent PNG extracted from the official template).
    logo = Image.open(LOGO).convert("RGBA")
    image.paste(logo, (LOGO_X, LOGO_Y), logo)

    draw = ImageDraw.Draw(image)

    # Left app icon.
    icon_path = app_dir / "icons" / "appicon_128.png"
    if icon_path.exists():
        icon = Image.open(icon_path).convert("RGBA")
        if icon.size != (ICON_BOX, ICON_BOX):
            icon = icon.resize((ICON_BOX, ICON_BOX), Image.Resampling.LANCZOS)
        image.paste(icon, (LEFT_CX - ICON_BOX // 2, ICON_Y), icon)

    name_font = fit_font(draw, base_name, 30, True, 180)
    centered_text(draw, base_name, LEFT_CX, NAME_Y, name_font, (58, 52, 137))
    centered_text(draw, "Portable", RIGHT_TEXT_CENTER, RIGHT_TEXT_Y,
                  load_font(28, False), (74, 74, 74))

    if destination is None:
        output_dir = app_dir / "resources"
        output_dir.mkdir(parents=True, exist_ok=True)
        destination = output_dir / "splash.jpg"
    destination.parent.mkdir(parents=True, exist_ok=True)
    image.save(destination, "JPEG", quality=95, subsampling=0, optimize=True)
    return destination


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--only", help="generate only this app id (sample mode)")
    args = parser.parse_args()

    made = 0
    for app_dir in sorted(APPS_DIR.iterdir()):
        if not app_dir.is_dir() or app_dir.name == "_template":
            continue
        config_path = app_dir / "config.json"
        if not config_path.exists():
            continue
        config = json.loads(config_path.read_text(encoding="utf-8"))
        app_id = config["Id"]
        if args.only and app_id != args.only:
            continue
        destination = None
        if args.only:
            destination = SAMPLE_DIR / f"splash_sample_final_{app_id}.jpg"
        output = make_splash(app_dir, app_id, config["Name"], destination)
        print(output)
        made += 1
    print(f"Generated {made} splash images")
    return 0


if __name__ == "__main__":
    sys.exit(main())
