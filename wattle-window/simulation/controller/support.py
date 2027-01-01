"""Shared development utilities and exact Window capture comparisons."""

import hashlib
import sys
from pathlib import Path

package_root = Path(__file__).resolve().parents[2]
utils_root = package_root / "utils"
if not utils_root.is_dir():
    utils_root = package_root.parent / "utils"
sys.path.insert(0, str(utils_root))
from controller import Pipe, digest, dump, require, sample, stop, wait


def layer_frame(w, h, scale_120, background, layer):
    """RGB reference for a 128×64 layer inset 16 logical pixels from top right."""
    base = bytes(background)
    if not layer:
        return base * (w * h)
    margin, width, height = (n * scale_120 // 120 for n in (16, 128, 64))
    require(margin + width <= w and margin + height <= h, "capture rectangle bounds")
    row = base * (w - margin - width) + bytes(layer) * width + base * margin
    return base * (w * margin) + row * height + base * (w * (h - margin - height))


def changed_pixels(before, after, width):
    """Skip equal scanlines; count a pixel once even if all three channels differ."""
    stride = width * 3
    require(width > 0 and len(before) == len(after) and len(before) % stride == 0, "RGB frame sizes")
    for start in range(0, len(before), stride):
        left = before[start:start + stride]
        right = after[start:start + stride]
        if left != right:
            for i in range(0, stride, 3):
                if left[i:i + 3] != right[i:i + 3]:
                    yield i // 3, start // stride


def xrgb_digest(rgb, byteorder):
    """Hash packed P6 pixels as zero-padded XRGB8888 words in the requested byte order."""
    require(len(rgb) % 3 == 0 and byteorder in ("little", "big"), "XRGB capture format")
    pixels = bytearray(len(rgb) // 3 * 4)
    red, green, blue = (2, 1, 0) if byteorder == "little" else (1, 2, 3)
    pixels[red::4] = rgb[0::3]
    pixels[green::4] = rgb[1::3]
    pixels[blue::4] = rgb[2::3]
    return hashlib.sha256(pixels).hexdigest()
