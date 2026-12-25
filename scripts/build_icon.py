"""Regenerate the checked-in DLDM Windows icon. Uses only the standard library."""

from pathlib import Path
from struct import pack
from zlib import compress, crc32


SIZES = (16, 24, 32, 48, 64, 128, 256)
AMBER = bytes.fromhex("FFB434")
INK = bytes.fromhex("372100")


def sample(x, y):
    """Draw in a 16-unit square, mirroring the strokes about the vertical axis."""
    x = abs(x - 8)
    radius = 4.8
    inset = 8 - radius
    if max(x - inset, 0)**2 + max(abs(y - 8) - inset, 0)**2 > radius**2:
        return 0

    # Round-ended strokes, two units wide. Align stem and tray to whole
    # pixels at 16 px so their middle lines stay crisp in the taskbar.
    shaft = x*x + max(3.5 - y, y - 9, 0)**2
    t = min(3, max(0, (x + 9 - y) / 2))
    arrow = (x - t)**2 + (y - (9 - t))**2
    tray = max(x - 4, 0)**2 + (y - 12)**2
    lip = (x - 4)**2 + max(10.5 - y, y - 12, 0)**2
    return 2 if min(shaft, arrow, tray, lip) <= 1 else 1


def chunk(name, data):
    return pack(">I", len(data)) + name + data + pack(">I", crc32(name + data))


def frame(size):
    # Render each size independently with subpixel coverage for curved edges.
    steps = 8 if size <= 64 else 4
    unit = 16 / (size * steps)
    rows = bytearray()
    for y in range(size):
        rows.append(0)  # PNG filter None
        half = []
        for x in range(size // 2):
            points = [sample((x*steps + dx + 0.5) * unit, (y*steps + dy + 0.5) * unit)
                      for dy in range(steps) for dx in range(steps)]
            bg, fg = points.count(1), points.count(2)
            count = bg + fg
            rgb = bytes(round((b*bg + f*fg) / count) for b, f in zip(AMBER, INK)) if count else bytes(3)
            half.append(rgb + bytes([round(255 * count / len(points))]))
        rows.extend(b"".join(half + half[::-1]))
    header = pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
            + chunk(b"IDAT", compress(rows, 9)) + chunk(b"IEND", b""))


def main():
    directory = bytearray(pack("<HHH", 0, 1, len(SIZES)))
    data = bytearray()
    for size in SIZES:
        png = frame(size)
        offset = 6 + 16 * len(SIZES) + len(data)
        side = size % 256  # ICONDIR encodes 256 as zero.
        directory.extend(pack("<BBBBHHII", side, side, 0, 0, 1, 32, len(png), offset))
        data.extend(png)
    root = Path(__file__).resolve().parents[1] / "src"
    path = root / "desktop/windows/runner/resources/app_icon.ico"
    path.write_bytes(directory + data)
    print(f"Generated {path} ({len(SIZES)} sizes)")


if __name__ == "__main__":
    main()
