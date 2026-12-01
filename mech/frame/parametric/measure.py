"""Measure the iPod 6G mid-frame from the two aligned scans (datum frame) -> params_measured.json + web/lip/pocket outlines."""
import sys,json,pathlib,numpy as np,trimesh
HERE=pathlib.Path(__file__).parent
sys.path.insert(0,str(HERE))
from hmap import raster
from scipy import ndimage as ndi
A=trimesh.load(HERE/'scan_front_registered.stl');B=trimesh.load(HERE/'scan_rear_registered.stl')
res=0.1;x0,y0=-31.0,-51.5;nx,ny=621,1031
Ht=raster(A,res,x0,y0,nx,ny,'max',+1);Hb=raster(B,res,x0,y0,nx,ny,'min',-1)
def fill(H,r):
    m=np.isfinite(H); dist,idx=ndi.distance_transform_edt(~m,return_indices=True); F=H[tuple(idx)];F[dist>r]=np.nan;return F
T=fill(Ht,4);Bm=fill(Hb,4)
np.savez(HERE/'_heightmaps.npz',T=T,B=Bm,x0=x0,y0=y0,res=res)
xs=x0+res*np.arange(nx);ys=y0+res*np.arange(ny);X,Y=np.meshgrid(xs,ys)
P=[];N=[]
for M in (A,B):
    p,f=trimesh.sample.sample_surface_even(M,300000);P.append(p);N.append(M.face_normals[f])
P=np.vstack(P);N=np.vstack(N)
q=lambda v,s=0.05: float(np.round(v/s)*s)
def wall(axis,sgn,a,b,band):
    o=1-axis; k=(sgn*P[:,axis]>band)&(np.abs(N[:,2])<0.4)&(P[:,o]>=a)&(P[:,o]<b)
    ou=k&(sgn*N[:,axis]>0.7); inn=k&(sgn*N[:,axis]<-0.7)
    xo=np.median(sgn*P[ou,axis]); vi=sgn*P[inn,axis]; vi=vi[(vi>xo-1.6)&(vi<xo-0.3)]
    return xo,(np.median(vi) if len(vi)>20 else np.nan)
long_runs=[(-46,-43.25),(-43.25,-31),(-31,-26.75),(-26.75,-21.25),(-21.25,-18.75),(-18.75,-9),(-9,-4.5),(-4.5,1.5),(1.5,16.5),(16.5,19),(19,24.5),(24.5,28.75),(28.75,40.5)]
side=[]
for a,b in long_runs:
    o1,i1=wall(0,1,a,b,25);o2,i2=wall(0,-1,a,b,25)
    mm=(np.abs(X)>=27.9)&(np.abs(X)<=28.6)&(Y>=a)&(Y<b)
    side.append(dict(y0=a,y1=b,x_out=q((o1+o2)/2),x_in=q(np.nanmean([i1,i2])),asym_out=round(float(o1-o2),2),
                     z_top=q(np.nanpercentile(T[mm],80)),z_bot=q(np.nanpercentile(Bm[mm],20))))
end=[]
for a,b in [(10.5,15.75),(15.75,16.5),(16.5,22.75),(22.75,26)]:
    o1,i1=wall(1,-1,a,b,45);o2,i2=wall(1,-1,-b,-a,45)
    mm=(-Y>=47.5)&(-Y<=48.6)&(np.abs(X)>=a)&(np.abs(X)<b)
    end.append(dict(x0=a,x1=b,y_out=q((o1+o2)/2),y_in=q(np.nanmean([i1,i2])),asym=round(float(o1-o2),2),z_top=q(np.nanpercentile(T[mm],80)),z_bot=q(np.nanpercentile(Bm[mm],20))))
# outer envelope
def fitpos(axis,sgn,lo,hi):
    o=1-axis;k=(np.abs(N[:,2])<0.4)&(sgn*N[:,axis]>0.9)&(P[:,o]>lo)&(P[:,o]<hi)&(sgn*P[:,axis]>25)
    return np.percentile(sgn*P[k,axis],97)
web=(T>-0.6)&(T<0.6)&(Bm>-1.0)
lip=(T>0.8)&(Y>-5)&(Y<2)
pocket=(T<-3.0)&(np.abs(X)<13)&(Y<-44)
lv=lambda m:(q(np.nanmedian(T[m])),q(np.nanmedian(Bm[m])))
params=dict(datum='SCAN frame: Z=0 on the REAR face of the rib web, +Z toward the back shell, +Y toward the LCD end; X/Y centred on the outer walls. midframe.py rotates to the mech/frame datum.',
    long_sides=side,bottom_end=end,web_levels=lv(web),lip_levels=lv(lip),pocket_levels=lv(pocket))
json.dump(params,open(HERE/'params_measured.json','w'),indent=1)
np.savez(HERE/'_masks.npz',web=web,lip=lip,pocket=pocket,x0=x0,y0=y0,res=res)
for r in side: print(r)
for r in end: print(r)
print('web',params['web_levels'],'lip',params['lip_levels'],'pocket',params['pocket_levels'])
