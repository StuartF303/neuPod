# Mid-frame rebuilt from the scans

`frame_from_scan.step` — the cast mid-frame as one valid solid, rebuilt from the front and rear Metro X
scans (6 Nov 2026). Fit to the scan surface: median 0.08 mm, 90 % within 0.24 mm.

Frame (since 30 Nov 2026): **world** frame, like every exported file. Units are mm, X/Y are centred on the
case, +Y points toward the LCD, +X is right viewed from the front, and Z = 0 is the back shell's outer back
face, so the part sits flat, face up. The crossbar faces the FRONT panel; the first version of this model
had the frame upside down. It was flipped and registered to `parametric/` (median 0.18 mm between the two
models). Overall depth 7.1.

| feature | rear face Z | front face Z |
|---|---|---|
| dock strap (rear-most) | 2.2 | 3.1 |
| side walls, lower half | ≈ 3.3 | ≈ 7.7 |
| rib grid (the board sits on its front face) | 7.1 | 7.7 |
| crossbar / divider (touches the front panel) | 7.1 | 9.2 |

Pipeline: `merge_frame.py <raw-scan-folder>` (register the halves, level on the rib face, height maps,
flat levels) → `build_slabs.py` (stack of Z-slabs, one outline set per slab, fused into one solid).

Not captured (scanner limits): the screw holes and locating pins (filled/too thin), walls thinner than
0.15 mm, undercuts and anything only visible side-on. Side walls are slightly stepped where they slope.
Use calipers for pins, screw holes and the wall clips.

See `parametric/` for the parametric CadQuery model with flat walls (v0.6). It fits the scan to a median of
0.09 mm, it is what `mech/parts/midframe.py` uses, and it is the one to use for case-fit work.
