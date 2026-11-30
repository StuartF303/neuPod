# Mid-frame — parametric model from the scans (v0.4)

`midframe_v0_4.step` is the cast mid-frame as one valid CadQuery solid. Every wall is a flat face built from
measured runs, so the outside (what the case has to fit) has clean planes and proper edges. The slab model
`../frame_from_scan.step` has stepped walls instead. The two agree to a median of 0.22 mm.

Datum: same as `../README.md`. Units are mm. X/Y are centred on the outer walls, +Y points toward the LCD, and
+X is to the right viewed from the front. Z = 0 is the front-most face (dock bar), and −Z points toward the
back shell.

Fit to the scans (`deviation_v0_4.json`): the scan sits a median of 0.09 mm from the model, and 77 % of the
scan is within 0.2 mm.

## Outer envelope

| | value | source |
|---|---|---|
| width over the clip ridges | 60.10 | scan; check with calipers |
| width over the side pads | 58.90 | scan; check with calipers |
| width over the intermediate sections / plain wall | 57.80 / 57.10 | scan |
| length | 100.50 | scan; check with calipers |
| plan corner radius | 4.4 | scan (constrained circle fit, 3 of 4 corners) |
| side wall thickness: plain / at pads | ≈0.75 / ≈1.4 | scan |
| depth: dock strap front face to rib-web rear face | 5.30 | scan; matches the caliper reading of 5.3 |
| depth including the crossbar divider (y −3.3…0, stands 1.55 proud on the rear) | 6.85 | scan; confirm the divider on the part |
| dock strap thickness | 0.75 | caliper |

**Dock end (v0.4):** the end wall is one continuous band across the full width (y −50.25…−47.3), and the
dock strap (0.75 thick, between the pocket walls at x ±13.2) is its front-most face. `build()` asserts that
the model is a single solid.

**Side clips (v0.3):** each side has three clips, at y −25.4…−22.7, −3.6…−0.5 and 19.6…23.0. Each
is a pad (x ±29.5) carrying a catch ridge (x ±30.05) 1.35 mm tall at the wall's rear end. They line up in Y
with the latch windows in the back shell (`../../case/`).

The pad pattern along the long sides (`params_measured.json → long_sides`) matches left and right to within
0.1 mm, so the model is mirrored. The top end is not symmetric. Its blocks are listed in `FEATURES`.

## Files

| file | role |
|---|---|
| `midframe.py` | builds the model and exports STEP/STL (`python midframe.py`) |
| `params_measured.json` | wall-run table, bottom-end runs and Z levels, all written by `measure.py` |
| `outlines.json` | traced outlines of the rib web, divider and dock-pocket floor, written by `outlines.py` |
| `deviation.py` | compares the model with the scans and writes a JSON summary and a heatmap PNG |
| `scan_rear_registered.stl`, `scan_front_registered.stl` | the two scan halves (`1106_03frame_top`, `frame-new1-btm`), cleaned, levelled and registered in the scan frame |
| `hmap.py` | turns the meshes into height maps |

To rebuild from the registered scans: `python measure.py && python outlines.py && python midframe.py &&
python deviation.py`.

How the scans were registered: the halves were roughly aligned using their principal axes, then matched with
point-to-plane ICP (tried from four starting orientations), then each half was levelled on its own web face.
In-plane rotation was set by making the left and right wall runs symmetric (correction −0.41°). The halves
only overlap on vertical walls, so their Z offset is set by the assumed web thickness `WEB_T` = 0.35.

## Needs calipers

1. Rib web thickness. This model assumes 0.35, while `frame_from_scan` got 0.6. The value moves the front
   half of the frame relative to the rear by the same amount.
2. Rail height on a plain section of the side wall.
3. Width over the pads, and length.
4. Screw holes, locating pins and wall clips. The scans don't resolve these, so they aren't modelled.
