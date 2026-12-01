"""Mid-frame v0.5 in the back shell v0.1: interference and side clearance -> fit_check.{json,png}"""
import json, pathlib, sys
import numpy as np, trimesh, cadquery as cq, matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
HERE = pathlib.Path(__file__).parent
sys.path.insert(0, str(HERE)); sys.path.insert(0, str(HERE.parent / "frame" / "parametric"))
import back_shell as bs
import midframe as mf

shell = bs.build(centred=True)                        # case-centred X/Y, mech-datum Z
frame = mf.build().translate((0, 0, mf.p.RIB_Z_TOP))
clash = frame.intersect(shell)
vol = clash.val().Volume() if clash.vals() else 0.0
cq.exporters.export(frame, str(HERE / "_frame.stl"), tolerance=0.01, angularTolerance=0.1)
cq.exporters.export(shell, str(HERE / "_shell.stl"), tolerance=0.01, angularTolerance=0.1)
F = trimesh.load(HERE / "_frame.stl"); S = trimesh.load(HERE / "_shell.stl")

# outward-facing side faces of the frame that sit inside the shell (below the rim)
p, f = trimesh.sample.sample_surface_even(F, 60000)
n = F.face_normals[f]
k = (np.abs(n[:, 2]) < 0.3) & ((p[:, 0] * n[:, 0] / 30 ** 2 + p[:, 1] * n[:, 1] / 50 ** 2) > 0.0005) \
    & (p[:, 2] < bs.Z_RIM) & ((np.abs(p[:, 0]) > 27) | (np.abs(p[:, 1]) > 47))
p, n = p[k], n[k]
res = [trimesh.proximity.closest_point(S, p[i:i + 3000]) for i in range(0, len(p), 3000)]
cp = np.vstack([r[0] for r in res]); d = np.hstack([r[1] for r in res])
inside = S.contains(p) if S.is_watertight else np.zeros(len(p), bool)
gap = np.where(inside, -d, d)                       # negative = frame face inside shell material

def region(mask):
    g = gap[mask]
    return None if not len(g) else dict(n=int(len(g)), min=round(float(g.min()), 3),
                                        median=round(float(np.median(g)), 3), max=round(float(g.max()), 3))
ax_ = np.abs(p[:, 0]); ay = np.abs(p[:, 1])
clip_y = np.zeros(len(p), bool)
for c0, c1 in mf.CLIP_Y:
    clip_y |= (p[:, 1] > c0) & (p[:, 1] < c1)
rep = dict(
    interference_volume_mm3=round(vol, 2),
    rim_z=bs.Z_RIM,
    clip_ridges=region(clip_y & (ax_ > 29.8)),
    clip_pads=region(clip_y & (ax_ > 29.3) & (ax_ <= 29.8)),
    side_pads_other=region(~clip_y & (ax_ > 29.2) & (ay < 47)),
    plain_side_walls=region(~clip_y & (ax_ > 28) & (ax_ <= 29.2) & (ay < 47)),
    ends=region(ay >= 49),
)
json.dump(rep, open(HERE / "fit_check.json", "w"), indent=1)
print(json.dumps(rep, indent=1))

fig, axs = plt.subplots(2, 1, figsize=(22, 9))
for a, s in zip(axs, [1, -1]):
    m = (s * p[:, 0] > 27) & (np.abs(p[:, 1]) < 50)
    sc = a.scatter(p[m, 1], p[m, 2], c=gap[m], s=2, cmap="RdYlGn", vmin=-0.4, vmax=0.8)
    a.axhline(bs.Z_RIM, c="k", lw=.6); a.set_xticks(range(-50, 51, 5)); a.grid(alpha=.3)
    a.set_title(f"{'+X' if s > 0 else '-X'} side of the mid-frame: gap to the back shell (mm; red = clash), "
                f"black line = shell rim"); plt.colorbar(sc, ax=a)
plt.tight_layout(); plt.savefig(HERE / "fit_check.png", dpi=55)
for f_ in ("_frame.stl", "_shell.stl"):
    (HERE / f_).unlink()
