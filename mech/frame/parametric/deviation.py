import trimesh,numpy as np,matplotlib,json,pathlib,sys
HERE=pathlib.Path(__file__).parent;sys.path.insert(0,str(HERE))
import midframe as mf, cadquery as cq
matplotlib.use('Agg');import matplotlib.pyplot as plt
cq.exporters.export(mf.build(),str(HERE/'_scanframe.stl'),tolerance=0.01,angularTolerance=0.1)
mdl=trimesh.load(HERE/'_scanframe.stl')
A=trimesh.load(HERE/'scan_rear_registered.stl');B=trimesh.load(HERE/'scan_front_registered.stl')
P=np.vstack([trimesh.sample.sample_surface_even(M,60000)[0] for M in (A,B)])
cp,d,tri=trimesh.proximity.closest_point(mdl,P)
sd=d*np.sign(((P-cp)*mdl.face_normals[tri]).sum(1))   # + = scan outside model
pm,_=trimesh.sample.sample_surface_even(mdl,60000)
_,dA,_=trimesh.proximity.closest_point(A,pm);_,dB,_=trimesh.proximity.closest_point(B,pm);dm=np.minimum(dA,dB)
st=dict(scan_to_model_median=float(np.median(d)),p90=float(np.percentile(d,90)),within_0p1=float((d<.1).mean()),within_0p2=float((d<.2).mean()),
        model_to_scan_median=float(np.median(dm)),model_p90=float(np.percentile(dm,90)))
json.dump(st,open(HERE/'deviation_v0_2.json','w'),indent=1);print(st)
fig,ax=plt.subplots(1,3,figsize=(24,13))
for a,(nm,pts,val) in zip(ax,[('scan->model, viewed from the rear (rib side)',P,sd),('scan->model, viewed from the front (board side)',P,sd),('model->scan (missing/extra model)',pm,dm)]):
    o=np.argsort(pts[:,2]) if 'rear' in nm or 'model->' in nm else np.argsort(-pts[:,2])
    sc=a.scatter(pts[o,0],pts[o,1],c=val[o],s=1,cmap='coolwarm' if 'model->' not in nm else 'magma_r',vmin=-0.4 if 'model->' not in nm else 0,vmax=0.4)
    a.set_aspect('equal');a.set_title(nm,fontsize=14);plt.colorbar(sc,ax=a,shrink=.5,label='mm');a.grid(alpha=.3)
plt.tight_layout();plt.savefig(HERE/'deviation_v0_2.png',dpi=60)
