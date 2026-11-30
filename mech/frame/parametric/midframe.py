"""
iPod Classic 6G (A1238) mid-frame — parametric CadQuery model from the Metro X scans, v0.5

Unlike ../frame_from_scan.step (a stack of Z-slabs, stepped walls), every wall here is a flat face:
the outside is built from a table of wall runs, so the faces that matter for the case fit are clean
planes joined at proper edges.

Datum (v0.5): mm; X/Y centred on the outer walls; +Y toward the LCD / hold-switch end; +X right viewed
from the front; Z = 0 at the top of the crossbar = the inside (back) face of the front panel, which is
also level with the top of the display (Stuart, calipers); -Z toward the back shell.

Orientation: the crossbar side faces the FRONT (it touches the back of the front panel), so the scan
half "1106_03frame_top" is the front face and "frame-new1-btm" the rear. The scan frame (params_measured.json)
already has +Z toward the front, so to_datum() only shifts Z. (mech/params.py and ../frame_from_scan.step
assume the opposite way round.)

Caliper checks: 6.75 over the crossbar (sets CROSSBAR_TOP), 5.30 elsewhere (dock strap to rib web), dock
strap 0.75.

Construction (2.5D):
  * long side rails  – table of runs along Y (outer/inner wall, Z range), mirrored L/R
  * bottom end wall  – table of runs along X, mirrored
  * lower corners    – rounded blocks clipped to the outer envelope
  * one-off blocks   – FEATURES (asymmetric top end, latch tab, dock pocket walls)
  * rib web, divider, dock pocket floor – outlines traced from the scan (outlines.json); the internal
    frame will be redesigned, so these are reference geometry
  * everything clipped to the outer envelope (rounded rectangle)

Values marked CALIPER should be overridden by hand measurement.
"""
import json, pathlib
import cadquery as cq

HERE = pathlib.Path(__file__).parent
M = json.loads((HERE / "params_measured.json").read_text())
OUT = json.loads((HERE / "outlines.json").read_text())

# ---------------------------------------------------------------- parameters
ENV_W = 58.9          # outer envelope width over the pads (clip ridges stand 0.6 proud)  CALIPER
ENV_L = 100.5         # outer envelope length                   CALIPER
ENV_R = 4.4           # plan corner radius
WEB_T = 0.35          # rib web thickness: the halves only overlap on vertical walls, so this
                      # sets the front/rear registration. frame_from_scan got 0.6.  CALIPER
CROSSBAR_TOP = 1.45    # crossbar top above the web face: 6.75 overall by calipers (scan read 1.55)
# Dock end (scan frame). The end wall is one continuous band across the full width, and the dock strap
# spans between the pocket walls, 0.75 thick (caliper), with its front face as the frame's front-most face.
END_Y_IN = 47.3                 # inner edge of the end band (scan: 47.3-47.5)
END_Z = (-4.25, 0.1)            # end band front / rear faces
STRAP = dict(x=13.2, y0=-49.45, y1=-44.45, z_front=-5.30, t=0.75)   # t: CALIPER 0.75
# Asymmetric / one-off features (x0, x1, y0, y1, z0, z1) — measured from height maps
# Side clips: inside each of the three "intermediate" runs sits a clip pad (x 29.5) carrying a
# catch ridge (x 30.05) at the FRONT end of the wall; the ridges line up with the latch windows just
# under the back shell's rim.  Scan frame: (y0, y1), mirrored L/R.
CLIP_Y = [(-25.4, -22.7), (-3.6, -0.5), (19.6, 23.0)]
CLIP_PAD_X, CLIP_RIDGE_X = 29.5, 30.05
CLIP_PAD_Z, CLIP_RIDGE_Z = (-3.9, 0.6), (-0.75, 0.6)

# (scan-frame x0, x1, y0, y1, z0, z1); left/right as seen from the front
FEATURES = {
    "top_end_bar":            (-29.45, 29.45, 48.3, 50.25, -0.30, 0.40),
    "upper_ledge_left":       (-29.45, -27.8, 40.5, 48.3, -0.40, 0.30),
    "upper_block_right":      (27.8, 29.45, 40.5, 48.3, -2.05, 0.10),
    "upper_flange_right":     (26.0, 27.8, 43.5, 48.3, -2.10, -1.70),
    "latch_tab_right":        (23.5, 27.8, 28.0, 29.6, -4.00, -1.80),
    "dock_pocket_wall_a":      (-13.2, -12.4, -49.45, -44.45, -5.30, 0.10),
    "dock_pocket_wall_b":      (12.4, 13.2, -49.45, -44.45, -5.30, 0.10),
}
CORNER = dict(y_from=-46.0, z_top=0.1, z_bot=-4.3, wall=1.4)


def box(x0, x1, y0, y1, z0, z1):
    return (cq.Workplane("XY").box(x1 - x0, y1 - y0, z1 - z0, centered=False)
            .translate((x0, y0, z0)))


def envelope(h0=-8, h1=8):
    return (cq.Workplane("XY").workplane(offset=h0)
            .rect(ENV_W, ENV_L).extrude(h1 - h0).edges("|Z").fillet(ENV_R))


def outline_solid(poly, z0, z1):
    wp = cq.Workplane("XY").workplane(offset=z0)
    s = wp.polyline([tuple(p) for p in poly["outer"][:-1]]).close().extrude(z1 - z0)
    for h in poly["holes"]:
        s = s.cut(cq.Workplane("XY").workplane(offset=z0 - 1)
                  .polyline([tuple(p) for p in h[:-1]]).close().extrude(z1 - z0 + 2))
    return s


def build():
    parts = []
    # long side rails, mirrored
    for r in M["long_sides"]:
        for s in (1, -1):
            x0, x1 = sorted((s * r["x_in"], s * r["x_out"]))
            parts.append(box(x0, x1, r["y0"], r["y1"], r["z_bot"], r["z_top"]))
    # bottom end band, mirrored: outer face steps from the measured runs, one continuous band
    for r in M["bottom_end"]:
        for s in (1, -1):
            x0, x1 = sorted((s * max(r["x0"], 12.4), s * (r["x1"] + 0.5)))
            parts.append(box(x0, x1, -r["y_out"], -END_Y_IN, *END_Z))
    # dock strap
    parts.append(box(-STRAP["x"], STRAP["x"], STRAP["y0"], STRAP["y1"],
                     STRAP["z_front"], STRAP["z_front"] + STRAP["t"]))
    # lower corners: envelope corner minus inner offset
    for s in (1, -1):
        blk = box(min(s * 25.5, s * 30), max(s * 25.5, s * 30), -51, CORNER["y_from"],
                  CORNER["z_bot"], CORNER["z_top"])
        inner = (cq.Workplane("XY").workplane(offset=-9)
                 .rect(ENV_W - 2 * CORNER["wall"], ENV_L - 2 * CORNER["wall"])
                 .extrude(18).edges("|Z").fillet(ENV_R - CORNER["wall"]))
        parts.append(blk.cut(inner))
    for f in FEATURES.values():
        parts.append(box(*f))
    # traced features
    for p in OUT["web"]:
        parts.append(outline_solid(p, -WEB_T, 0.0))
    for p in OUT["lip"]:
        parts.append(outline_solid(p, -WEB_T, CROSSBAR_TOP))

    body = parts[0]
    for p in parts[1:]:
        body = body.union(p, clean=True)
    body = body.intersect(envelope())
    for c0, c1 in CLIP_Y:                      # clips go outside the pad envelope
        for s in (1, -1):
            for xo, (z0, z1) in ((CLIP_PAD_X, CLIP_PAD_Z), (CLIP_RIDGE_X, CLIP_RIDGE_Z)):
                x0, x1 = sorted((s * 27.9, s * xo))
                body = body.union(box(x0, x1, c0, c1, z0, z1))
    n = len(body.solids().vals())
    assert n == 1, f"model is not one piece ({n} solids)"
    return body


def to_datum(body):
    """scan frame -> datum: Z = 0 at the crossbar top (inside face of the front panel)."""
    return body.translate((0, 0, -CROSSBAR_TOP))


if __name__ == "__main__":
    frame = to_datum(build())
    cq.exporters.export(frame, str(HERE / "midframe_v0_5.step"))
    cq.exporters.export(frame, str(HERE / "midframe_v0_5.stl"), tolerance=0.01, angularTolerance=0.1)
    bb = frame.val().BoundingBox()
    print(f"bbox {bb.xlen:.2f} x {bb.ylen:.2f} x {bb.zlen:.2f}  z {bb.zmin:.2f}..{bb.zmax:.2f}  "
          f"vol {frame.val().Volume():.0f} mm3  valid {frame.val().isValid()}")
