#!/usr/bin/env python3
"""Screen classifiers for the GT5P replay loop (no model in the loop).

  screen.py panel FILE   grim capture of the panel (960x540): RPCS3's save-data overlay, which
                         the Pitlink tap cannot see ->  "list SEL" | "confirm" | "none"
  screen.py logo FILE    Pitlink frame: correlation with the top-left "GRAN TURISMO 5 Prologue"
                         logo that My Page, the menus and the load screen carry and a playing
                         replay does not (its watermark sits bottom-right). > 0.55 = not playing.
  screen.py sel FILE     Pitlink frame at 640x360 of My Page: the selected menu item's label is the
                         only lit text in the label row -> "replay" | "other X0 X1" | "none"
                         (none = the menu has idled away, or this is not My Page).

Calibrated 2026-12-03 on car12 (BCUS98158): the list draws a white rule under each entry
(rows 198 and 333), the "Load this data?" dialog one rule at row 300; the selected list entry
is ~13 grey levels lighter than the other. Logo score: menus 0.60-0.93, replay/race -0.17-0.08.
"""
import sys

import numpy as np
from PIL import Image

# where the logo sits in a 640x360 frame; the template PNG is the mask of its lit pixels
LOGO_BOX = (30, 16, 186, 34)


def grey(path, size):
    return np.asarray(Image.open(path).convert("L").resize(size), dtype=np.float32)


def rule(a, y):
    band = a[y - 2:y + 3, 40:920]
    return bool((band.mean(axis=1) > 150).any() and band.max(axis=0).min() > 90)


def panel(path):
    a = grey(path, (960, 540))
    if rule(a, 198) and rule(a, 333):
        e = [float(a[75:190, 320:900].mean()), float(a[210:325, 320:900].mean())]
        return f"list {0 if e[0] >= e[1] else 1}"
    if rule(a, 300):
        return "confirm"
    return "none"


def logo(path, template):
    x0, y0, x1, y1 = LOGO_BOX
    t = (grey(template, (640, 360))[y0:y1, x0:x1] > 110).astype(np.float32)
    a = grey(path, (640, 360))[y0:y1, x0:x1]
    a, t = a - a.mean(), t - t.mean()
    return float((a * t).sum() / (np.sqrt((a * a).sum() * (t * t).sum()) + 1e-6))


def sel(path, template):
    row = grey(path, (640, 360))[314:327]
    cols = np.where((row > 120).sum(axis=0) > 0)[0]
    if len(cols) < 8 or cols.max() - cols.min() > 90:   # nothing lit, or not a single label
        return "none"
    x0, x1 = int(cols.min()), int(cols.max())
    t = np.asarray(Image.open(template).convert("L"), dtype=np.float32)   # 36x13, label starts at x=2
    best = 0.0
    for x in range(max(0, x0 - 5), min(640 - t.shape[1], x0 + 2) + 1):
        w = row[:, x:x + t.shape[1]]
        wz, tz = w - w.mean(), t - t.mean()
        best = max(best, float((wz * tz).sum() / (np.sqrt((wz * wz).sum() * (tz * tz).sum()) + 1e-6)))
    return "replay" if best > 0.8 and 26 <= x1 - x0 <= 36 else f"other {x0} {x1}"


if __name__ == "__main__":
    if sys.argv[1] == "panel":
        print(panel(sys.argv[2]))
    elif sys.argv[1] == "sel":
        print(sel(sys.argv[2], sys.argv[3]))
    else:
        print(f"{logo(sys.argv[2], sys.argv[3]):.2f}")
