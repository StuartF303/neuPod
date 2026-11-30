"""Cast mid-frame: the parametric scan model in mech/frame/parametric/ (1106_03frame_top = FRONT face,
frame-new1-btm = rear face), placed in the datum.

Front: the board sits directly on the rib-web front face (Z 0); the crossbar between the grid and the
LCD window stands CROSSBAR_FRONT_H proud and touches the front panel, level with the display top.
Rear: the outer walls run FRAME_WALL_REAR_D behind the web and the dock strap is the rear-most part.
pocket_grid() still uses the rib positions in params.py (±LOWER_RIB_X below the screw rib, UPPER_RIB_X above).
"""
from functools import lru_cache
from pathlib import Path

from .. import params as p
from .common import Part, box, cyl, rounded_box

CAST = (0.62, 0.64, 0.66)
PIN = (0.9, 0.2, 0.2)


def _xr(x, w):
    return x - w / 2, x + w / 2


def pocket_grid():
    """name -> (x0, y0, x1, y1): pockets behind the board, clipped to the board outline."""
    bx = p.BOARD_W / 2
    hw = p.RIB_W / 2
    yl0 = max(p.BOTTOM_WALL_Y, p.BOARD_BOTTOM_Y)
    ys0, ys1 = p.SCREW_RIB_Y - p.SCREW_RIB_W / 2, p.SCREW_RIB_Y + p.SCREW_RIB_W / 2
    yc0, yc1 = p.CENTRE_SPLIT_Y - p.CROSS_RIB_W / 2, p.CENTRE_SPLIT_Y + p.CROSS_RIB_W / 2
    yt = min(p.DIVIDER_Y0, p.BOARD_TOP_Y)
    lx = p.LOWER_RIB_X
    ul, ur = p.UPPER_RIB_X
    return {
        "UL": (-bx, ys1, ul - hw, yt),
        "UC": (ul + hw, ys1, ur - hw, yt),
        "UR": (ur + hw, ys1, bx, yt),
        "LL": (-bx, yl0, -lx - hw, ys0),
        "LR": (lx + hw, yl0, bx, ys0),
        "LC_upper": (-lx + hw, yc1, lx - hw, ys0),
        "LC_lower": (-lx + hw, yl0, lx - hw, yc0),
    }


def _load(path, name):
    import importlib.util
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


@lru_cache(maxsize=1)
def _frame_shape():
    """The parametric scan model (mech/frame/parametric/midframe.py), placed in the datum, with the board
    screw holes cut through the screw rib."""
    pm = _load(Path(__file__).resolve().parents[1] / "frame" / "parametric" / "midframe.py", "neupod_midframe_param")
    frame = pm.place(pm.build())
    for sx, sy in p.SCREW_POS:
        frame = frame.cut(cyl(sx, sy, p.FRAME_Z_REARMOST - 1, p.SCREW_D, 12))
    return frame


def midframe():
    return Part("midframe", _frame_shape(), CAST, "frame",
                notes="parametric scan model v0.6: crossbar faces the front panel, walls and dock strap toward the back")


def locating_pins():
    parts = []
    for i, sx in enumerate((-p.PIN_PITCH / 2, p.PIN_PITCH / 2)):
        parts.append(Part(f"pin_{'L' if i == 0 else 'R'}",
                          cyl(sx, 0.0, p.RIB_Z_TOP, p.PIN_D, p.RIB_GAP + p.PIN_H), PIN, "frame",
                          notes="datum pin"))
    return parts
