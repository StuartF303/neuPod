"""
Dock insert (the black plastic bezel in the back shell's dock hole): replacement with a USB-C opening, v0.1

Stuart's calipers (30 Nov 2026), original insert: 30 x 5 overall, 1.5 thick at the thickest point, two
PH000 screws 27 apart threading into small step-ups on the shell (1.4 thick there). A lip passes through
the 23 x 4 hole in the steel (0.3 thick there) and sits flush with the outside.
Assumed: lip = hole less 0.1 a side, 0.3 deep; flange 1.2 thick behind the steel, cut back around the
metal tabs (2.5 x ~4, indents in the plastic); the plastic behind each tab (DOCK_INSERT_EAR_T, a guess)
is what the screw clamps.

The USB-C opening clears a plug's metal shell (8.25 x 2.4) with ~0.3 a side. The receptacle mouth must sit
flush with, or just behind, the insert's outer face, or the cable's moulded body has to fit in the hole too.

Frames: build() in the mech datum (params.py); build(centred=True) in case-centred X/Y; the exported files
are in the world frame (Z = 0 on the back shell's outer back face).
Still to confirm: screw size and length, what the screws thread into (probably the mid-frame's bottom end
band, ~1.5 behind the flange), and the X position of the hole (0.4 off centre, from the scan).
"""
import pathlib, sys
import cadquery as cq

HERE = pathlib.Path(__file__).parent
sys.path.insert(0, str(HERE.parents[1]))
sys.path.insert(0, str(HERE))
from mech import params as p  # noqa: E402
import back_shell as bs  # noqa: E402

L_W, L_H, L_T, L_R = p.DOCK_AP_W - 0.2, p.DOCK_AP_H - 0.2, p.DOCK_AP_WALL_T, max(p.DOCK_AP_R - 0.1, 0.1)
F_W, F_H = p.DOCK_INSERT[0], p.DOCK_INSERT[1]
F_T = p.DOCK_INSERT[2] - L_T                        # 1.2
F_R = 0.5                                           # estimate
USBC_OPEN = (8.9, 3.2, 1.0)                         # W, H, corner R
USBC_CX, USBC_ZC = 0.0, 0.0                         # opening centre relative to the insert centre


def _plate(w, h, t, r, y0):
    return (cq.Workplane("XZ").rect(w, h).extrude(-t).edges("|Y").fillet(r).translate((0, y0, 0)))


def build(centred=False):
    y_out = bs.END_OUT_Y
    lip = _plate(L_W, L_H, L_T, L_R, y_out)
    flange = _plate(F_W, F_H, F_T, F_R, y_out + L_T)
    body = lip.union(flange)
    for sx in (-1, 1):                    # clear the step-ups, then an ear on each step-up face
        x = sx * p.DOCK_INSERT_SCREW_PITCH / 2
        bw, bh = p.DOCK_BOSS_WH
        clear = (cq.Workplane("XZ").rect(bw + 0.2, min(bh + 0.2, F_H + 1)).extrude(-(p.DOCK_BOSS_T - L_T))
                 .translate((x, y_out + L_T, 0)))                     # indent for the metal tab
        ear = (cq.Workplane("XZ").rect(bw + 1.6, F_H).extrude(-p.DOCK_INSERT_EAR_T)
               .translate((x, y_out + p.DOCK_BOSS_T, 0))
               .intersect(cq.Workplane("XZ").rect(F_W, F_H).extrude(-5).translate((0, y_out, 0))))
        body = body.cut(clear).union(ear)
    w, h, r = USBC_OPEN
    opening = cq.Workplane("XZ").rect(w, h).extrude(-10).edges("|Y").fillet(r).translate((USBC_CX, y_out - 2, USBC_ZC))
    body = body.cut(opening)
    for sx in (-1, 1):
        hole = cq.Workplane("XZ").circle(p.DOCK_INSERT_SCREW_D / 2).extrude(-10).translate(
            (sx * p.DOCK_INSERT_SCREW_PITCH / 2, y_out - 2, 0))
        body = body.cut(hole)
    body = cq.Workplane("XY").add(body.val().fix())             # heal the ear/flange seam
    body = body.translate((p.DOCK_AP_CX, 0, p.DOCK_AP_ZC))
    return body if centred else body.translate((0, p.FRAME_CY, 0))


if __name__ == "__main__":
    s = p.to_world(build())
    cq.exporters.export(s, str(HERE / "dock_insert_usbc_v0_1.step"))
    cq.exporters.export(s, str(HERE / "dock_insert_usbc_v0_1.stl"), tolerance=0.005, angularTolerance=0.1)
    bb = s.val().BoundingBox()
    print(f"bbox {bb.xlen:.2f} x {bb.ylen:.2f} x {bb.zlen:.2f}  z {bb.zmin:.2f}..{bb.zmax:.2f}  valid {s.val().isValid()}")
