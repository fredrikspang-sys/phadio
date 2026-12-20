import numpy as np, sys, json
from scipy.ndimage import median_filter
fps=22050/64
def env_of(k):
    d=np.load('/workspace/beatmatch_pycf/feat/%s.npz'%k)
    nz=lambda x:(x-x.mean())/(x.std()+1e-9)
    e=nz(d['o'])+0.7*nz(d['lo']); return e-e.min(), d['lo'], d['o']
def gridfit(e,t0,t1,lo,hi,step=0.01,pstep=0.002):
    best=None
    for bpm in np.arange(lo,hi,step):
        P=60/bpm
        for ph in np.arange(0,P,pstep):
            k0=np.ceil((t0-ph)/P); k1=np.floor((t1-ph)/P)
            idx=np.round((ph+np.arange(k0,k1+1)*P)*fps).astype(int)
            idx=idx[(idx>=2)&(idx<len(e)-2)]
            v=np.max([e[idx+o] for o in (-2,-1,0,1,2)],axis=0).mean()
            if best is None or v>best[0]: best=(v,bpm,ph)
    return best
def rfit(x,y,thr=0.04):
    m=np.ones(len(x),bool)
    for _ in range(5):
        c=np.polyfit(x[m],y[m],1); r=y-np.polyval(c,x); m=np.abs(r)<thr
    return c,r,m
def beats(k,t0,t1,bpm0):
    e,lo,o=env_of(k)
    v,bpm,ph=gridfit(e,t0,t1,bpm0-1.5,bpm0+1.5)
    P=60/bpm
    ks=np.arange(np.ceil((t0-ph)/P),np.floor((t1-ph)/P)+1).astype(int)
    pred=ph+ks*P
    w=int(0.09*fps); tb=[]
    for t in pred:
        c=int(round(t*fps)); seg=e[c-w:c+w+1]
        tb.append((c-w+np.argmax(seg))/fps)
    tb=np.array(tb)
    c,r,m=rfit(ks,tb)
    # downbeat phase: low-band onset at beats
    L=np.array([lo[max(0,int(round(t*fps))-3):int(round(t*fps))+4].max() for t in tb])
    O=np.array([o[max(0,int(round(t*fps))-3):int(round(t*fps))+4].max() for t in tb])
    ph4=[(round(float(L[ks%4==p].mean()),2), round(float(O[ks%4==p].mean()),2)) for p in range(4)]
    # chroma novelty per beat for downbeat
    return dict(k=k,t0=t0,t1=t1,bpm_grid=bpm,P=c[0],c0=c[1],bpm_fit=60/c[0],inl=int(m.sum()),n=len(ks),resid_ms=float(np.std(r[m])*1000),ks=ks.tolist(),tb=tb.tolist(),ph4=ph4)
if __name__=='__main__':
    for spec in sys.argv[1:]:
        k,a,b,bpm0=spec.split(':')
        R=beats(k,float(a),float(b),float(bpm0))
        print(k,a,b,'grid bpm %.3f | fit bpm %.3f P %.5f c0 %.4f inliers %d/%d resid %.1f ms'%(R['bpm_grid'],R['bpm_fit'],R['P'],R['c0'],R['inl'],R['n'],R['resid_ms']))
        print('   ks mod4 low/all:',R['ph4'])
        ks=np.array(R['ks']); tb=np.array(R['tb'])
        # local tempo per 8 beats
        lt=['%d@%.2f:%.2f'%(ks[i],tb[i],60*8/(tb[min(i+8,len(tb)-1)]-tb[i])) for i in range(0,len(tb)-1,8)]
        print('   local:',' '.join(lt))
        json.dump(R,open('/workspace/beatmatch_pycf/grid_%s_%s_%s.json'%(k,a,b),'w'))
