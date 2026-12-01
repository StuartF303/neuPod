"""Turn web / lip / pocket masks into simplified 2D outlines (mm) -> outlines.json"""
import numpy as np,json,pathlib
HERE=pathlib.Path(__file__).parent
from scipy import ndimage as ndi
from skimage import measure,morphology
from shapely.geometry import Polygon,MultiPolygon
from shapely.ops import unary_union
m=np.load(HERE/'_masks.npz');x0,y0,res=float(m['x0']),float(m['y0']),float(m['res'])
def polys(mask,open_px=1,close_px=3,min_area=1.5,simp=0.08):
    k=morphology.disk(1)
    mk=ndi.binary_closing(mask,structure=morphology.disk(close_px))
    mk=ndi.binary_opening(mk,structure=morphology.disk(open_px))
    mk=morphology.remove_small_objects(mk,int(min_area/res/res))
    mk=morphology.remove_small_holes(mk,int(1.0/res/res))
    lab,n=ndi.label(mk); out=[]
    for i in range(1,n+1):
        cs=measure.find_contours(np.pad(lab==i,1).astype(float),0.5)
        rings=[Polygon(np.c_[x0+res*(c[:,1]-1),y0+res*(c[:,0]-1)]) for c in cs if len(c)>4]
        rings=[r.buffer(0) for r in rings if r.area>0.05]
        if not rings: continue
        rings.sort(key=lambda r:-r.area); shp=rings[0]
        for r in rings[1:]: shp=shp.difference(r) if shp.contains(r.representative_point()) else shp
        out.append(shp.simplify(simp,preserve_topology=True))
    return unary_union(out)
O={}
for name in ['web','lip','pocket']:
    g=polys(m[name]); gs=list(g.geoms) if isinstance(g,MultiPolygon) else [g]
    O[name]=[dict(outer=list(map(list,np.round(np.array(p.exterior.coords),3))),holes=[list(map(list,np.round(np.array(h.coords),3))) for h in p.interiors]) for p in gs if p.area>1]
    print(name,len(O[name]),'polys, area %.1f'%sum(p.area for p in gs), 'verts',sum(len(p.exterior.coords) for p in gs))
json.dump(O,open(HERE/'outlines.json','w'))
