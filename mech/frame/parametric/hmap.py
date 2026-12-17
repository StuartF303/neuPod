import numpy as np
def raster(M,res,x0,y0,nx,ny,mode='max',normal_sign=None):
    H=np.full((ny,nx),np.nan)
    T=M.triangles; N=M.face_normals
    if normal_sign is not None:
        keep=normal_sign*N[:,2]>0.05; T=T[keep]
    for t in T:
        mn=t.min(0);mx=t.max(0)
        i0=max(int(np.floor((mn[0]-x0)/res)),0);i1=min(int(np.ceil((mx[0]-x0)/res)),nx-1)
        j0=max(int(np.floor((mn[1]-y0)/res)),0);j1=min(int(np.ceil((mx[1]-y0)/res)),ny-1)
        if i1<i0 or j1<j0: continue
        xs=x0+res*np.arange(i0,i1+1);ys=y0+res*np.arange(j0,j1+1)
        X,Y=np.meshgrid(xs,ys)
        a,b,c=t; v0=b[:2]-a[:2];v1=c[:2]-a[:2]; d=v0[0]*v1[1]-v0[1]*v1[0]
        if abs(d)<1e-12: continue
        px=X-a[0];py=Y-a[1]
        u=(px*v1[1]-py*v1[0])/d; w=(v0[0]*py-v0[1]*px)/d
        ins=(u>=-1e-9)&(w>=-1e-9)&(u+w<=1+1e-9)
        if not ins.any(): continue
        z=a[2]+u*(b[2]-a[2])+w*(c[2]-a[2])
        sub=H[j0:j1+1,i0:i1+1]
        if mode=='max': new=np.where(ins&~(sub>=z),z,sub)
        else: new=np.where(ins&~(sub<=z),z,sub)
        H[j0:j1+1,i0:i1+1]=new
    return H
