"""
iPod Classic 6G (A1238) stainless back shell: parametric CadQuery model from the Metro X scans, v0.1

Frames: build() returns the shell in the mech datum (mech/params.py: Z = 0 at the board rear face =
rib-web front face, origin at the frame's locating pins); build(centred=True) keeps X/Y centred on the
case; to_world() (used for the exported files) puts the outer back face on Z = 0 so it sits flat, face up,
top end at +Y. Units are mm, +X is right viewed from the front.

The shell is two lofts through rounded-rectangle sections, outer minus inner, plus the dock hole.

Where the numbers come from:
  * The curved back (outer, lower 3.25 mm) comes from back-out_mesh. That scan sees only the curved back,
    not the straight sides or the rim, and it reads ~1 % small against the inside scan. Its widths are
    therefore scaled by OUT_SCALE so they meet the inside scan's outer wall.
  * The straight sides, rim and inner wall come from back_in_mesh, which was levelled on the rim. Its
    outer size, 62.1 x 103.5, agrees with Apple's 61.8 x 103.5.
  * Depth back-to-rim (BACK_DEPTH 8.3, scan) and the rim position (RIM_BELOW_FRONT_IN 0.71 below the
    frame crossbar top, calipers) come from mech/params.py. The rim position puts the mid-frame's clip
    ridges in the shell's latch windows, as expected.
  * The inside of the curved back (floor) did not scan (polished steel), so the floor is an estimate.
  * The dock hole comes from mech/params.py: 23 x 4 in the steel with small corner radii, top edge 1.4 below
    the rim (calipers, insert removed), centre X 0.4 (scan). Around the hole the end wall is thinned to
    0.3 from the inside, a pocket where the plastic dock insert's flange sits (see dock_insert.py).
"""
import pathlib, sys
import cadquery as cq

HERE = pathlib.Path(__file__).parent
sys.path.insert(0, str(HERE.parents[1]))
from mech import params as p  # noqa: E402

# ---------------------------------------------------------------- placement / depth   (CALIPER)
Z_RIM = p.Z_RIM                 # 0.71 below the crossbar top (calipers)
DEPTH = p.BACK_DEPTH            # outer back face to rim, 8.3 (scan)   CALIPER
FLOOR_T = p.BACK_SHELL_WALL     # back thickness: estimate, floor did not scan
Z_BACK = Z_RIM - DEPTH

# ---------------------------------------------------------------- outer sections
# (height above back face, W, L, plan corner R)
OUT_SCALE = (61.65 / 60.85, 103.2 / 102.48)        # back-out -> back-in scale at the junction
_back_out = [  # raw back-out fits: rounded-rectangle fit per Z slice
    (0.0, 50.0, 92.2, 4.8),          # edge of the flat back (flat within 1.8 deg: 49 x 91)
    (0.25, 52.87, 94.83, 5.25),
    (0.5, 54.61, 96.45, 5.5),
    (1.5, 57.97, 99.67, 5.95),
    (2.0, 58.95, 100.64, 6.15),
    (2.5, 59.71, 101.39, 6.3),
    (3.25, 60.70, 102.33, 6.3),
]
OUTER = [(h, w * OUT_SCALE[0], l * OUT_SCALE[1], r) for h, w, l, r in _back_out] + [
    # back-in outer wall, (depth below rim -> height), corner R 6.1 (fit 5.85..6.35)
    (DEPTH - 3.75, 61.65, 103.20, 6.1),
    (DEPTH - 2.25, 61.97, 103.43, 6.1),
    (DEPTH - 1.25, 62.13, 103.55, 6.1),
    (DEPTH, 62.10, 103.50, 6.1),
]

# ---------------------------------------------------------------- inner sections
# (height above back face, W, L, R). Rim region and side walls come from back-in, the floor is an estimate.
INNER = [
    (FLOOR_T, 53.0, 94.6, 3.0),          # estimate: floor edge, outer minus ~1 mm wall
    (1.5, 56.4, 98.1, 3.6),              # estimate
    (DEPTH - 5.25, 59.5, 100.8, 4.3),    # back-in
    (DEPTH - 4.25, 59.9, 101.3, 4.3),    # straight wall, excluding the tabs: 59.9 at 4-5 below the rim,
    (DEPTH - 1.75, 60.05, 101.38, 4.3),  #   60.05 at 0.3-1.6 below the rim
    (DEPTH - 0.75, 60.31, 102.35, 4.6),  # rim lead-in
    (DEPTH, 60.40, 102.50, 4.7),
]
WALL_T_SIDE = (OUTER[-2][1] - INNER[-3][1]) / 2     # ~1.1 at the straight wall (scan)

# ---------------------------------------------------------------- side-wall latch features (back-in)
# Windows: recesses in the inner wall just below the rim (wall out to x 30.5). The three on each side
# line up in Y with the mid-frame's clip ridges; -X has an extra one at the bottom corner.
LATCH_WINDOWS = [(-25.5, -22.0), (-4.0, -0.5), (19.5, 23.0)]
EXTRA_WINDOW_NEG_X = (-46.0, -41.0)
WINDOW_X, WINDOW_DEPTH = 30.5, 1.6            # half-width at the recess, depth below the rim
# Tabs: ~3 mm-wide strips standing ~0.3 proud of the inner wall (x 29.7), 2.1-5.1 below the rim,
# every ~10 mm along both sides, including directly under each window.
TAB_Y = [-34.5, -24.5, -14.5, -2.5, 11.0, 21.0, 31.5, 41.5]
TAB_W, TAB_X, TAB_Z = 3.0, 29.7, (2.1, 5.1)    # TAB_Z = depth range below the rim

# ---------------------------------------------------------------- dock hole (mech/params.py)
DOCK_W, DOCK_H, DOCK_CX, DOCK_R = p.DOCK_AP_W, p.DOCK_AP_H, p.DOCK_AP_CX, p.DOCK_AP_R
DOCK_ZC = p.DOCK_AP_ZC
END_OUT_Y = -51.63              # outer face of the bottom end wall at the hole height (OUTER loft, case-centred)
INSERT_POCKET = (p.DOCK_INSERT[0] + 0.4, p.DOCK_INSERT[1] + 0.4)   # flange recess, 0.2 clearance a side


def _section(z, w, l, r):
    f = cq.Face.makeFromWires(cq.Wire.makePolygon(
        [cq.Vector(-w / 2, -l / 2, z), cq.Vector(w / 2, -l / 2, z),
         cq.Vector(w / 2, l / 2, z), cq.Vector(-w / 2, l / 2, z)], close=True))
    return f.fillet2D(r, f.Vertices()).outerWire()


def _loft(sections, z0, extra_top=0.0):
    wires = [_section(z0 + h, w, l, r) for h, w, l, r in sections]
    if extra_top:
        h, w, l, r = sections[-1]
        wires.append(_section(z0 + h + extra_top, w, l, r))
    return cq.Workplane("XY").add(cq.Solid.makeLoft(wires, ruled=False))


def build(centred=False):
    outer = _loft(OUTER, Z_BACK)
    inner = _loft(INNER, Z_BACK, extra_top=1.0)
    shell = outer.cut(inner)
    def blk(x0, x1, y0, y1, z0, z1):
        return cq.Workplane("XY").box(x1 - x0, y1 - y0, z1 - z0, centered=False).translate((x0, y0, z0))
    for sgn in (1, -1):
        wins = LATCH_WINDOWS + ([EXTRA_WINDOW_NEG_X] if sgn < 0 else [])
        for y0, y1 in wins:
            x0, x1 = sorted((sgn * 29.5, sgn * WINDOW_X))
            shell = shell.cut(blk(x0, x1, y0, y1, Z_RIM - WINDOW_DEPTH, Z_RIM + 0.1))
        for yc in TAB_Y:
            x0, x1 = sorted((sgn * TAB_X, sgn * 30.4))
            shell = shell.union(blk(x0, x1, yc - TAB_W / 2, yc + TAB_W / 2, Z_RIM - TAB_Z[1], Z_RIM - TAB_Z[0]))
    dock = (cq.Workplane("XZ").rect(DOCK_W, DOCK_H).extrude(-6).edges("|Y").fillet(DOCK_R)
            .translate((DOCK_CX, END_OUT_Y - 3, DOCK_ZC)))
    shell = shell.cut(dock)
    y_pocket = END_OUT_Y + p.DOCK_AP_WALL_T                           # leave 0.3 of steel around the hole
    pocket = blk(DOCK_CX - INSERT_POCKET[0] / 2, DOCK_CX + INSERT_POCKET[0] / 2, y_pocket, y_pocket + 2.0,
                 DOCK_ZC - INSERT_POCKET[1] / 2, DOCK_ZC + INSERT_POCKET[1] / 2)
    shell = shell.cut(pocket)
    for sx in (-1, 1):                                             # screw step-ups, 1.4 thick from the outside
        boss = (cq.Workplane("XZ").circle(p.DOCK_BOSS_D / 2).extrude(-(p.DOCK_BOSS_T - p.DOCK_AP_WALL_T))
                .translate((DOCK_CX + sx * p.DOCK_INSERT_SCREW_PITCH / 2, y_pocket, DOCK_ZC)))
        tap = (cq.Workplane("XZ").circle(0.45).extrude(-2.0)
               .translate((DOCK_CX + sx * p.DOCK_INSERT_SCREW_PITCH / 2, END_OUT_Y + 0.2, DOCK_ZC)))
        shell = shell.union(boss).cut(tap)
    return shell if centred else shell.translate((0, p.FRAME_CY, 0))


if __name__ == "__main__":
    s = p.to_world(build())
    cq.exporters.export(s, str(HERE / "back_shell_v0_1.step"))
    cq.exporters.export(s, str(HERE / "back_shell_v0_1.stl"), tolerance=0.01, angularTolerance=0.1)
    bb = s.val().BoundingBox()
    print(f"bbox {bb.xlen:.2f} x {bb.ylen:.2f} x {bb.zlen:.2f}  z {bb.zmin:.2f}..{bb.zmax:.2f}  "
          f"valid {s.val().isValid()}  side wall {WALL_T_SIDE:.2f}")
