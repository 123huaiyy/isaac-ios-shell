#!/usr/bin/env python3
"""Extract the highest-resolution application icon from a local Windows PE executable
(e.g. isaac-ng.exe) and emit Apple iOS AppIcon PNG files without needing Pillow.
Supports both PNG-compressed RT_ICON entries and 32-bit/24-bit DIB BMP icons.
"""
from __future__ import annotations

import struct
import sys
import zlib
from pathlib import Path

import pefile


def _png_chunk(tag: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(tag + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)


def encode_rgba_png(w: int, h: int, rgba: bytes) -> bytes:
    raw = bytearray()
    stride = w * 4
    for y in range(h):
        raw.append(0)  # filter type None
        raw.extend(rgba[y * stride : (y + 1) * stride])
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", zlib.compress(bytes(raw), 6))
        + _png_chunk(b"IEND", b"")
    )


def decode_simple_png_rgba(blob: bytes) -> tuple[int, int, bytes] | None:
    """Decode standard 8-bit RGBA/RGB PNG (no interlace) into raw RGBA bytes."""
    if not blob.startswith(b"\x89PNG\r\n\x1a\n"):
        return None
    pos = 8
    w = h = bd = ct = 0
    idat = bytearray()
    while pos + 8 <= len(blob):
        length, ctype = struct.unpack(">I4s", blob[pos : pos + 8])
        cdata = blob[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h, bd, ct, comp, filt, interlace = struct.unpack(">IIBBBBB", cdata)
            if bd != 8 or ct not in (2, 6) or interlace != 0:
                return None
        elif ctype == b"IDAT":
            idat.extend(cdata)
        elif ctype == b"IEND":
            break
    if not w or not h:
        return None
    bpp = 4 if ct == 6 else 3
    stride = w * bpp
    raw = zlib.decompress(bytes(idat))
    recon = bytearray(h * stride)
    off = 0
    for y in range(h):
        ftype = raw[off]
        off += 1
        row_start = y * stride
        prev_start = (y - 1) * stride
        for x in range(stride):
            v = raw[off + x]
            a = recon[row_start + x - bpp] if x >= bpp else 0
            b = recon[prev_start + x] if y > 0 else 0
            c = recon[prev_start + x - bpp] if (y > 0 and x >= bpp) else 0
            if ftype == 0:
                p = v
            elif ftype == 1:
                p = (v + a) & 0xFF
            elif ftype == 2:
                p = (v + b) & 0xFF
            elif ftype == 3:
                p = (v + ((a + b) >> 1)) & 0xFF
            elif ftype == 4:
                pa = abs(b - c)
                pb = abs(a - c)
                pc = abs(a + b - 2 * c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                p = (v + pr) & 0xFF
            else:
                return None
            recon[row_start + x] = p
        off += stride
    if bpp == 4:
        return (w, h, bytes(recon))
    rgba = bytearray(w * h * 4)
    for i in range(w * h):
        rgba[i * 4 : i * 4 + 3] = recon[i * 3 : i * 3 + 3]
        rgba[i * 4 + 3] = 255
    return (w, h, bytes(rgba))


def decode_dib_icon_rgba(blob: bytes) -> tuple[int, int, bytes] | None:
    if len(blob) < 40:
        return None
    hdr_sz, w, h2, planes, bpp, comp = struct.unpack_from("<IiiHHI", blob, 0)
    if hdr_sz < 40 or w <= 0 or h2 <= 0 or comp != 0:
        return None
    h = h2 // 2
    if bpp not in (24, 32):
        return None
    pix_off = hdr_sz
    row_bytes = ((w * bpp + 31) // 32) * 4
    if pix_off + row_bytes * h > len(blob):
        return None
    rgba = bytearray(w * h * 4)
    # Check whether 32-bit icon actually carries non-zero alpha
    has_alpha = False
    if bpp == 32:
        for y in range(h):
            base = pix_off + y * row_bytes
            for x in range(w):
                if blob[base + x * 4 + 3] != 0:
                    has_alpha = True
                    break
            if has_alpha:
                break
    and_off = pix_off + row_bytes * h
    and_stride = ((w + 31) // 32) * 4
    for y in range(h):
        src_y = h - 1 - y
        base = pix_off + src_y * row_bytes
        for x in range(w):
            dst = (y * w + x) * 4
            if bpp == 32:
                b, g, r, a = blob[base + x * 4 : base + x * 4 + 4]
                if not has_alpha:
                    a = 255
            else:
                b, g, r = blob[base + x * 3 : base + x * 3 + 3]
                a = 255
            if not has_alpha and and_off + src_y * and_stride + (x >> 3) < len(blob):
                mask_bit = (blob[and_off + src_y * and_stride + (x >> 3)] >> (7 - (x & 7))) & 1
                if mask_bit:
                    a = 0
            rgba[dst : dst + 4] = bytes((r, g, b, a))
    return (w, h, bytes(rgba))


def resize_rgba_bilinear(w: int, h: int, rgba: bytes, tw: int, th: int) -> bytes:
    if w == tw and h == th:
        return rgba
    out = bytearray(tw * th * 4)
    for y in range(th):
        fy = (y + 0.5) * h / th - 0.5
        y0 = max(0, min(h - 1, int(fy)))
        y1 = min(h - 1, y0 + 1)
        wy = max(0.0, min(1.0, fy - y0))
        for x in range(tw):
            fx = (x + 0.5) * w / tw - 0.5
            x0 = max(0, min(w - 1, int(fx)))
            x1 = min(w - 1, x0 + 1)
            wx = max(0.0, min(1.0, fx - x0))
            i00 = (y0 * w + x0) * 4
            i10 = (y0 * w + x1) * 4
            i01 = (y1 * w + x0) * 4
            i11 = (y1 * w + x1) * 4
            dst = (y * tw + x) * 4
            for c in range(4):
                v0 = rgba[i00 + c] * (1.0 - wx) + rgba[i10 + c] * wx
                v1 = rgba[i01 + c] * (1.0 - wx) + rgba[i11 + c] * wx
                out[dst + c] = max(0, min(255, int(v0 * (1.0 - wy) + v1 * wy + 0.5)))
    # Composite onto dark Isaac background (#140F12) for Apple opaque AppIcon compliance
    for i in range(0, len(out), 4):
        a = out[i + 3] / 255.0
        out[i] = int(out[i] * a + 20 * (1.0 - a) + 0.5)
        out[i + 1] = int(out[i + 1] * a + 15 * (1.0 - a) + 0.5)
        out[i + 2] = int(out[i + 2] * a + 18 * (1.0 - a) + 0.5)
        out[i + 3] = 255
    return bytes(out)


def extract_ios_icons(exe_path: Path, out_dir: Path) -> bool:
    pe = pefile.PE(str(exe_path), fast_load=True)
    pe.parse_data_directories(directories=[pefile.DIRECTORY_ENTRY["IMAGE_DIRECTORY_ENTRY_RESOURCE"]])
    if not hasattr(pe, "DIRECTORY_ENTRY_RESOURCE"):
        return False

    best: tuple[int, int, int, bytes] | None = None  # (area, w, h, rgba)
    for entry in pe.DIRECTORY_ENTRY_RESOURCE.entries:
        if entry.id != 3:  # RT_ICON
            continue
        for icon_entry in entry.directory.entries:
            for lang_entry in icon_entry.directory.entries:
                data_rva = lang_entry.data.struct.OffsetToData
                size = lang_entry.data.struct.Size
                blob = pe.get_data(data_rva, size)
                decoded = decode_simple_png_rgba(blob) if blob.startswith(b"\x89PNG") else decode_dib_icon_rgba(blob)
                if decoded:
                    w, h, rgba = decoded
                    area = w * h
                    if best is None or area > best[0]:
                        best = (area, w, h, rgba)
    if best is None:
        return False

    _, w, h, rgba = best
    print(f"[icon] Extracted {w}x{h} official icon from {exe_path.name}")
    out_dir.mkdir(parents=True, exist_ok=True)
    targets = [
        ("AppIcon60x60@2x.png", 120),
        ("AppIcon60x60@3x.png", 180),
        ("AppIcon76x76@2x~ipad.png", 152),
    ]
    for name, dim in targets:
        scaled = resize_rgba_bilinear(w, h, rgba, dim, dim)
        (out_dir / name).write_bytes(encode_rgba_png(dim, dim, scaled))
        print(f"[icon]   wrote {name} ({dim}x{dim})")
    return True


if __name__ == "__main__":
    exe = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("E:/IsaacGame/isaac-ng.exe")
    out = Path(sys.argv[2]) if len(sys.argv) > 2 else Path("E:/IsaacIOS/work/v19720/icons")
    ok = extract_ios_icons(exe, out)
    raise SystemExit(0 if ok else 1)
