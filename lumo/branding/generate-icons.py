#!/usr/bin/env python3
"""Generate the Android launcher icons in misc/app_icons/ from the decided
square Lumo icon (navy square + single cyan L, no glow/gradient/gloss).

- app_icon.png: the square composition resized as-is.
- layered_app_icon_background.png: solid navy.
- layered_app_icon.png: the L extracted (alpha = fraction along navy->cyan),
  forced to the flat cyan, placed at 2/3 scale centered.  The adaptive-icon
  canvas is 108dp and launchers display the central 72dp, so 2/3 maps the
  square Windows composition onto the visible area unchanged (same L size,
  position and margins as the Windows icon; 90% enlarged it 1.35x and the
  circle mask clipped it).
- monochrome_app_icon.png: same placement, white with the L alpha, for the
  themed (monochrome) icon layer.
- misc/brand_icons/: in-app product logos (fre_product_logo,
  product_logo_name, chromelogo16) per density, derived from the square
  composition.  The widget preview image there is composited separately
  from the upstream preview (orb replaced by the Lumo icon).

Usage: generate-icons.py <path-to-lumo-icon-square-1600.png> <repo-root>
"""
import os
import sys

import numpy as np
from PIL import Image, ImageDraw, ImageFont

NAVY = np.array([25, 29, 73], dtype=float)
CYAN = np.array([0, 168, 222], dtype=float)

SIZES = {  # density: (app_icon px, layered px)
    "mipmap-mdpi": (48, 108),
    "mipmap-hdpi": (72, 162),
    "mipmap-xhdpi": (96, 216),
    "mipmap-xxhdpi": (144, 324),
    "mipmap-xxxhdpi": (192, 432),
}


def main() -> None:
    src_path, repo_root = sys.argv[1], sys.argv[2]
    base = os.path.join(repo_root, "misc", "app_icons")

    src = Image.open(src_path).convert("RGB")
    a = np.array(src).astype(float)

    v = CYAN - NAVY
    frac = np.clip(((a - NAVY) @ v) / (v * v).sum(), 0, 1)
    fg = np.zeros((a.shape[0], a.shape[1], 4), dtype=np.uint8)
    fg[:, :, 0:3] = CYAN.astype(np.uint8)
    fg[:, :, 3] = (frac * 255).round().astype(np.uint8)
    fg_img = Image.fromarray(fg, "RGBA")

    for density, (app_sz, lay_sz) in SIZES.items():
        out = os.path.join(base, density)
        src.resize((app_sz, app_sz), Image.LANCZOS).save(f"{out}/app_icon.png")
        Image.new("RGB", (lay_sz, lay_sz), (25, 29, 73)).save(
            f"{out}/layered_app_icon_background.png"
        )
        inner_sz = lay_sz * 2 // 3
        inner = fg_img.resize((inner_sz, inner_sz), Image.LANCZOS)
        canvas = Image.new("RGBA", (lay_sz, lay_sz), (0, 0, 0, 0))
        off = (lay_sz - inner_sz) // 2
        canvas.paste(inner, (off, off), inner)
        canvas.save(f"{out}/layered_app_icon.png")
        mono = np.zeros((lay_sz, lay_sz, 4), dtype=np.uint8)
        mono[:, :, 0:3] = 255
        mono[:, :, 3] = np.array(canvas)[:, :, 3]
        Image.fromarray(mono, "RGBA").save(f"{out}/monochrome_app_icon.png")
        print(density, "done")

    # In-app product logos, at the upstream drawable sizes.
    brand = os.path.join(repo_root, "misc", "brand_icons")
    for density, scale in (("mdpi", 1), ("hdpi", 1.5), ("xhdpi", 2),
                           ("xxhdpi", 3), ("xxxhdpi", 4)):
        out = os.path.join(brand, f"drawable-{density}")
        os.makedirs(out, exist_ok=True)
        fre_sz = int(130 * scale)
        src.resize((fre_sz, fre_sz), Image.LANCZOS).save(
            f"{out}/fre_product_logo.png")
        fav_sz = int(16 * scale)
        src.resize((fav_sz, fav_sz), Image.LANCZOS).save(
            f"{out}/chromelogo16.png")
        w, h = int(103 * scale), int(21 * scale)
        canvas = Image.new("RGBA", (w * 4, h * 4), (0, 0, 0, 0))
        canvas.paste(src.resize((h * 4, h * 4), Image.LANCZOS), (0, 0))
        font = ImageFont.truetype(
            "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf",
            int(h * 4 * 0.72))
        ImageDraw.Draw(canvas).text(
            (h * 4 + int(h * 4 * 0.28), h * 2), "Lumo", font=font,
            fill=(32, 33, 36, 255), anchor="lm")
        canvas.resize((w, h), Image.LANCZOS).save(
            f"{out}/product_logo_name.png")
        print("brand", density, "done")


if __name__ == "__main__":
    main()
