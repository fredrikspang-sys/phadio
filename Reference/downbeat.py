import numpy as np, sys, json, glob, librosa
fps=22050/64
def novelty(k, tb, ks):
    f=glob.glob('/workspace/beatmatch_pycf/src/%s_*.wav'%k)[0]
    y,sr=librosa.load(f,sr=22050)
    C=librosa.feature.chroma_cqt(y=y,sr=sr,hop_length=64)
    S=np.abs(librosa.stft(y,hop_length=64,n_fft=2048))
    # beat-synchronous means
    idx=np.round(tb*fps).astype(int)
    Cb=np.array([C[:,i:j].mean(1) if j>i else C[:,i] for i,j in zip(idx[:-1],idx[1:])]).T
    Sb=np.array([np.log(S[:,i:j].mean(1)+1e-6) if j>i else np.log(S[:,i]+1e-6) for i,j in zip(idx[:-1],idx[1:])]).T
    nov=np.zeros(Cb.shape[1]); 
    for i in range(1,Cb.shape[1]):
        a=Cb[:,max(0,i-2):i].mean(1); b=Cb[:,i:i+2].mean(1)
        nov[i]=1-np.dot(a,b)/(np.linalg.norm(a)*np.linalg.norm(b)+1e-9)
        a=Sb[:,max(0,i-2):i].mean(1); b=Sb[:,i:i+2].mean(1)
        nov[i]+= np.linalg.norm(b-a)/10
    kk=ks[:-1]
    return [round(float(nov[kk%4==p].mean()),3) for p in range(4)], [round(float(nov[kk%8==p].mean()),3) for p in range(8)]
for spec in sys.argv[1:]:
    k,a,b=spec.split(':')
    R=json.load(open(glob.glob('/workspace/beatmatch_pycf/grid_%s_*.json'%k)[0]))
    tb=np.array(R['tb']); ks=np.array(R['ks'])
    n4,n8=novelty(k,tb,ks)
    print(k,a,b,'chroma/timbre novelty by ks mod4',n4,' mod8',n8)
    print('   beats ks:t ',' '.join('%d%s@%.2f'%(q,'*' if q%4==0 else '',t) for q,t in zip(ks,tb)))
