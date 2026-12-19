#!/usr/bin/env python3
"""Deterministic framebuffer verification for Capyloon Xvfb smoke tests."""

import json
import sys
from PIL import Image, ImageChops, ImageStat


def basic_metrics(img: Image.Image) -> dict:
    rgb = img.convert("RGB")
    w, h = rgb.size
    stat = ImageStat.Stat(rgb)
    mean_rgb = [round(v, 2) for v in stat.mean]
    stddev_rgb = [round(v, 2) for v in stat.stddev]
    mean_stddev = round(sum(stat.stddev) / 3.0, 2)

    # Quantize to 32-level buckets to detect solid/blank frames reliably.
    small = rgb.resize((min(w, 160), min(h, 280)))
    buckets = {(r // 32, g // 32, b // 32) for (r, g, b) in small.getdata()}
    return {
        "width": w,
        "height": h,
        "mean_rgb": mean_rgb,
        "stddev_rgb": stddev_rgb,
        "mean_stddev": mean_stddev,
        "color_buckets": len(buckets),
    }


def center_crop(rgb: Image.Image) -> Image.Image:
    w, h = rgb.size
    return rgb.crop((int(w * 0.2), int(h * 0.2), int(w * 0.8), int(h * 0.75)))


def color_fractions(rgb: Image.Image) -> dict:
    crop = center_crop(rgb)
    pixels = list(crop.getdata())
    total = max(len(pixels), 1)
    blue = sum(1 for (r, g, b) in pixels if b > 150 and (b - r) > 80 and (b - g) > 40)
    green = sum(1 for (r, g, b) in pixels if g > 130 and (g - r) > 60 and (g - b) > 40)
    return {
        "blue_fraction": round(blue / total, 4),
        "green_fraction": round(green / total, 4),
    }


def cmd_check_shell(path: str) -> int:
    img = Image.open(path).convert("RGB")
    m = basic_metrics(img)
    ok = (
        m["width"] >= 300
        and m["height"] >= 500
        and m["mean_stddev"] >= 5.0
        and m["color_buckets"] >= 6
    )
    out = {"check": "shell", "path": path, "ok": ok, **m}
    print(json.dumps(out))
    return 0 if ok else 1


def cmd_check_before(path: str) -> int:
    img = Image.open(path).convert("RGB")
    m = basic_metrics(img)
    cf = color_fractions(img)
    ok = (
        m["width"] >= 300
        and m["height"] >= 500
        and m["mean_stddev"] >= 5.0
        and cf["blue_fraction"] >= 0.35
        and cf["green_fraction"] < 0.10
    )
    out = {"check": "before_click", "path": path, "ok": ok, **m, **cf}
    print(json.dumps(out))
    return 0 if ok else 1


def cmd_check_after(before_path: str, after_path: str) -> int:
    before = Image.open(before_path).convert("RGB")
    after = Image.open(after_path).convert("RGB")
    m = basic_metrics(after)
    cf = color_fractions(after)

    diff = ImageChops.difference(center_crop(before), center_crop(after))
    diff_stat = ImageStat.Stat(diff)
    mean_diff = round(sum(diff_stat.mean) / 3.0, 2)

    ok = (
        m["width"] >= 300
        and m["height"] >= 500
        and m["mean_stddev"] >= 5.0
        and cf["green_fraction"] >= 0.35
        and cf["blue_fraction"] < 0.10
        and mean_diff >= 30.0
    )
    out = {
        "check": "after_click",
        "before_path": before_path,
        "after_path": after_path,
        "ok": ok,
        "mean_center_diff": mean_diff,
        **m,
        **cf,
    }
    print(json.dumps(out))
    return 0 if ok else 1


def main() -> int:
    if len(sys.argv) < 3:
        print("Usage: verify-frames.py <check-shell|check-before|check-after> <png> [png2]", file=sys.stderr)
        return 2
    cmd = sys.argv[1]
    if cmd == "check-shell":
        return cmd_check_shell(sys.argv[2])
    if cmd == "check-before":
        return cmd_check_before(sys.argv[2])
    if cmd == "check-after" and len(sys.argv) >= 4:
        return cmd_check_after(sys.argv[2], sys.argv[3])
    print(f"Unknown or incomplete command: {sys.argv[1:]}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
