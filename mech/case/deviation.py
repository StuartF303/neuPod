"""Back shell model vs scans -> deviation_back_shell_v0_1.{json,png}"""
import json, pathlib, sys
import numpy as np, trimesh, matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
HERE = pathlib.Path(__file__).parent
sys.path.insert(0, str(HERE))
import back_shell as bs

import cadquery as cq
cq.exporters.export(bs.build(centred=True), str(HERE / "_shell_c.stl"), tolerance=0.01, angularTolerance=0.1)
mdl = trimesh.load(HERE / "_shell_c.stl")

# inside scan: rim at z = 0, shell toward -z  -> datum z = Z_RIM + z
A = trimesh.load(HERE / "scan_back_inside_rimlevel.stl")
A.apply_translation([0, 0, bs.Z_RIM])
# outside scan: back face at z = 0, +z out of the back -> rotate 180 about Y, scale XY, back face to Z_BACK
B = trimesh.load(HERE / "scan_back_outside_backlevel.stl")
B.apply_transform(trimesh.transformations.rotation_matrix(np.pi, [0, 1, 0]))
B.vertices[:, 0] *= bs.OUT_SCALE[0]
B.vertices[:, 1] *= bs.OUT_SCALE[1]
B.apply_translation([0, 0, bs.Z_BACK])

def pts(M, n, keep):
    p, f = trimesh.sample.sample_surface_even(M, n)
    nn = M.face_normals[f]
    k = keep(p, nn)
    return p[k]

# outside scan: keep the true outer skin (normal pointing away from the shell centre or out of the back)
PB = pts(B, 40000, lambda p, n: (n[:, 2] < -0.3) | ((p[:, 0] * n[:, 0] / 31 ** 2 + p[:, 1] * n[:, 1] / 52 ** 2) > 0.0008))
PB = PB[(PB[:, 2] < bs.Z_BACK + 3.6)]                     # the scan only covers the curved back
flat = (np.abs(PB[:, 0]) < 24) & (np.abs(PB[:, 1]) < 45)
PB = PB[~flat | (PB[:, 2] < bs.Z_BACK + 0.15)]            # drop scanner junk floating inside the flat back
PA = pts(A, 30000, lambda p, n: np.ones(len(p), bool))
PA = PA[(np.abs(PA[:, 0]) > 27) | ((np.abs(PA[:, 1]) > 48) & (np.abs(PA[:, 0]) > 13))]  # walls/rim; skip end blocks

out = {}
fig, ax = plt.subplots(1, 2, figsize=(18, 12))
for a, (name, P) in zip(ax, [("inside scan (walls, rim)", PA), ("outside scan (curved back)", PB)]):
    P = P[np.random.default_rng(0).choice(len(P), min(len(P), 12000), replace=False)]
    res = [trimesh.proximity.closest_point(mdl, P[i:i + 2000]) for i in range(0, len(P), 2000)]
    cp = np.vstack([r[0] for r in res]); d = np.hstack([r[1] for r in res]); tri = np.hstack([r[2] for r in res])
    sd = d * np.sign(((P - cp) * mdl.face_normals[tri]).sum(1))
    out[name] = dict(median=float(np.median(d)), p90=float(np.percentile(d, 90)),
                     within_0p1=float((d < 0.1).mean()), within_0p2=float((d < 0.2).mean()),
                     mean_signed=float(np.mean(sd)))
    o = np.argsort(P[:, 2])
    sc = a.scatter(P[o, 0], P[o, 1], c=sd[o], s=1, cmap="coolwarm", vmin=-0.4, vmax=0.4)
    a.set_aspect("equal"); a.grid(alpha=.3); a.set_title(f"{name}: scan -> model (+ = scan outside)")
    plt.colorbar(sc, ax=a, shrink=.5, label="mm")
plt.tight_layout(); plt.savefig(HERE / "deviation_back_shell_v0_1.png", dpi=55)
json.dump(out, open(HERE / "deviation_back_shell_v0_1.json", "w"), indent=1)
(HERE / "_shell_c.stl").unlink()
print(json.dumps(out, indent=1))
