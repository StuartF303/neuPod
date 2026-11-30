# Back shell (case base): parametric model from the scans, v0.1

`back_shell_v0_1.step` is the stainless back shell as one CadQuery solid, in the **world** frame: X/Y
centred, Z = 0 on the outer back face, so it sits flat, face up, top end at +Y. Inside `mech/` it's
built in the params datum (`build()`) and used by `mech/parts/shell.py`.

Fit to the scans (`deviation_back_shell_v0_1.json`):

| | median | within 0.1 mm | within 0.2 mm |
|---|---|---|---|
| outside (curved back) | 0.05 mm | 89 % | 92 % |
| inside (walls, rim) | 0.10 mm | 49 % | 73 % |

Most of the inside misses are the end blocks (dock and jack/insert), which aren't modelled yet.

## Dimensions

| | value | source |
|---|---|---|
| outer size at the rim | 62.1 × 103.5 | inside scan (Apple's figure is 61.8 × 103.5); check with calipers |
| outer plan corner radius | 6.1 | inside scan, fit to 4 corners (5.85–6.35) |
| inner size, straight wall | 60.05 near the rim, 59.9 at 4–5 mm deep, × 101.3 | inside scan |
| inner plan corner radius | 4.3 | inside scan |
| rim lead-in | inner 60.4 × 102.5 at the rim | inside scan |
| side wall thickness | ≈1.0–1.1 | inside scan (outer and inner face) |
| flat back | ≈49 × 91, rising into a curved edge ≈R6 over the first 3.5 mm | outside scan, scaled +1.3 % X / +0.7 % Y to meet the inside scan |
| back face to rim | 8.3 | `params.py`; check with calipers |
| rim position | 0.71 below the front panel's inside face (the crossbar top) | calipers (Stuart, 30 Nov): this puts the frame's clip ridges in the latch windows, as the fit check shows |
| floor thickness | 0.5 | estimate: the polished floor didn't scan |
| dock hole | 21 × 3, fully rounded ends, centre X 0.4, centre 3.6 mm below the rim | width measured; height and position from the scan (±1 mm), check with calipers |

**Latch features on the inner side walls** (inside scan):
- **Windows:** recesses out to x ±30.5, from the rim down to 1.6 mm, at y −25.5…−22, −4…−0.5 and
  19.5…23 on both sides. These match the Y positions of the mid-frame's three clip ridges. The −X side has
  an extra window at y −46…−41.
- **Tabs:** 3 mm-wide strips standing about 0.3 mm proud of the wall (x ±29.7), from 2.1 to 5.1 mm below
  the rim. There's one about every 10 mm (y −34.5, −24.5, −14.5, −2.5, 11, 21, 31.5, 41.5), including one
  directly under each window.

## Mid-frame fit (`fit_check.py` → `fit_check.json`, `fit_check.png`)

Mid-frame v0.6 with the crossbar facing the front panel and the rim 0.71 below its top (calipers):

| region | gap to the shell wall (median) |
|---|---|
| clip pads, against the tabs under the windows | 0.20 |
| clip ridges, inside the windows | 0.45 to the back of the window (they hook under the window's edge) |
| other side pads | 0.57 |
| plain side walls | 1.36 |
| ends | 0.87 |

There's no interference. The fit is snug at the clips and pads, and the plain walls stand clear.

## Needs calipers or a look at the donor

1. Shell outer width and length at the rim, inner width 2 mm below the rim, depth from back face to rim.
2. Dock hole: see the list in the PR / chat (height, distance from the rim, X position).
3. Jack/hold openings and the plastic top insert: these are in `params.py` but not modelled here.

## Files

`back_shell.py` (model), `deviation.py`, `fit_check.py`, and two scans: `scan_back_inside_rimlevel.stl`
(rim at z = 0, aligned to the model in XY) and `scan_back_outside_backlevel.stl` (back face at z = 0, with
the stand's feet removed).
