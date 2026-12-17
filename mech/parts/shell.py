"""Back shell (stainless tray) and front plate (bezel + glass)."""
from functools import lru_cache
from pathlib import Path

from .. import params as p
from .common import Part, box, cyl, rounded_box

STEEL = (0.72, 0.74, 0.76)
ALU = (0.85, 0.86, 0.88)
GLASS = (0.55, 0.75, 0.95)


@lru_cache(maxsize=1)
def _shell_shape():
    import importlib.util
    path = Path(__file__).resolve().parents[1] / "case" / "back_shell.py"
    spec = importlib.util.spec_from_file_location("neupod_back_shell", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod.build()


def back_shell():
    """The parametric scan model in mech/case/back_shell.py (lofted outer and inner, latch windows,
    wall tabs, dock hole), placed in the datum."""
    return Part("back_shell", _shell_shape(), STEEL, "shell",
                notes="stainless back shell from the scans; dock hole in the bottom end wall")


@lru_cache(maxsize=1)
def _insert_shape():
    import importlib.util
    path = Path(__file__).resolve().parents[1] / "case" / "dock_insert.py"
    spec = importlib.util.spec_from_file_location("neupod_dock_insert", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod.build()


def dock_insert():
    """Plastic dock bezel, redrawn with a USB-C opening (mech/case/dock_insert.py)."""
    return Part("dock_insert_usbc", _insert_shape(), (0.08, 0.08, 0.09), "shell",
                notes="replacement dock bezel: lip flush through the 23 x 4 steel hole, USB-C opening, 2 PH000 screws into the shell step-ups")


def rf_window():
    """RF-transparent plastic window region on the inner face of the back shell (keep-out marker)."""
    w, l = p.RF_WINDOW
    s = box(p.RF_WINDOW_X0, p.INSERT_Y0, p.Z_BACK_IN, p.RF_WINDOW_X0 + w, p.INT_Y1, p.Z_RIM)
    return Part("rf_window", s, (0.2, 0.8, 0.3), "shell", notes="plastic top insert beside the jack = the RF-transparent window (scan)")


def front_plate():
    """Bezel + glass as one slab with the LCD window and the wheel hole."""
    x0, x1 = -p.SHELL_W / 2, p.SHELL_W / 2
    y0, y1 = p.FRAME_CY - p.SHELL_L / 2, p.FRAME_CY + p.SHELL_L / 2
    plate = rounded_box(x0, y0, p.Z_FRONT_IN, x1, y1, p.Z_FRONT_OUT, p.SHELL_CORNER_R)
    lw, lh = p.LCD_ACTIVE
    ly0 = p.LCD_Y0 + (p.LCD_MODULE[1] - lh) / 2
    plate = plate.cut(box(-lw / 2, ly0, p.Z_FRONT_IN - 1, lw / 2, ly0 + lh, p.Z_FRONT_OUT + 1))
    plate = plate.cut(cyl(p.WHEEL_CX, p.WHEEL_CY, p.Z_FRONT_IN - 1, p.WHEEL_D, p.FRONT_PLATE_T + 2))
    return Part("front_plate", plate, ALU, "front", notes="bezel + glass as one slab")
