"""Prepares the map's ground for fac-view: a heightmap of the whole map in,
a small grid of heights out, which fac-view cuts into flat plates as the
Terrain plates page does (`src/view/ground.zig`).

    python3 terrain.py <heightmap.png> <out.u8> [--cells 512]

The heightmap is 8-bit gray, square, over the game's world from
(-324,698.83, -375,000) cm, 7,500 m a side, north up: 0 is off the map,
46 the sea, the rest land. A gray level is 1.948 m, 46 is -27.7 m: the
line through the map's resource nodes' heights (median miss 7.6 m).

Out: cells x cells bytes, row by row from the north-west: each cell's
height as a gray level, smoothed a little, 0 off the map and 46 the sea.
"""
import sys

import numpy as np
from PIL import Image

SEA = 46


def box_blur(a, r):
    k = 2 * r + 1
    p = np.pad(a, r, mode="edge")
    c = np.cumsum(np.cumsum(p, 0), 1)
    c = np.pad(c, ((1, 0), (1, 0)))
    return (c[k:, k:] - c[:-k, k:] - c[k:, :-k] + c[:-k, :-k]) / (k * k)


def main(argv):
    src, out = argv[1], argv[2]
    cells = int(argv[argv.index("--cells") + 1]) if "--cells" in argv else 512
    img = Image.open(src)
    g = np.array(img.convert("L") if img.mode not in ("L",) else img).astype(np.float64)
    f = g.shape[0] // cells
    g = g[: f * cells, : f * cells].reshape(cells, f, cells, f)
    void = (g == 0).mean(axis=(1, 3))
    sea = (g == SEA).mean(axis=(1, 3))
    landmask = g > SEA
    lsum = (g * landmask).sum(axis=(1, 3))
    lcnt = landmask.sum(axis=(1, 3))
    land = lcnt / (f * f) >= 0.5
    h = np.where(lcnt > 0, lsum / np.maximum(lcnt, 1), SEA)
    h = box_blur(h, 2)
    level = np.where(land, np.clip(np.round(h), SEA + 1, 255), np.where(sea >= void, SEA, 0))
    level.astype(np.uint8).tofile(out)
    print(f"{out}: {cells} x {cells} cells of {7500 / cells:.1f} m, {land.mean():.0%} land")


if __name__ == "__main__":
    main(sys.argv)
