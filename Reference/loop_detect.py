# Automatic detection of the longest fully rhythm-only, phrase-aligned loop segment (2-4 bars).
# Per beat on the beat grid:
#   HPSS (margin 2) -> harmonic energy 200-1500 Hz vs percussive energy 200-1500 Hz (tonality = H - P, dB)
#   melodic energy: harmonic 300-4000 Hz level
#   rhythm presence: percussive 200-4000 Hz and low band <150 Hz
# A beat is "tonal" if tonality > TONAL_THR (+6 dB) or melodic level is within MEL_THR (8 dB) of the song's melodic level.
# A beat is "rhythm present" if percussive mid or bass is within 12 dB of the song's typical rhythm level.
# Candidates: phrase-aligned starts (phrase grid = 16-beat phrases), lengths 16 then 8 beats (4 then 2 bars).
# Longest clean length wins; among equal lengths, the lowest mean tonality wins.
import numpy as np, soundfile as sf, glob, librosa, json, sys
sr=48000
db=lambda v: 10*np.log10(v+1e-20)
TONAL_THR=6.0; MEL_THR=8.0
def detect(path,grid,phrase_off,phrase_len=16,kmax=None,label=''):
    x=sf.read(path,dtype='float64')[0].mean(1).astype(np.float32)
    g=json.load(open(grid)); P,c0=g['P'],g['c0']
    nb=int((len(x)/sr-c0)/P)-1 if kmax is None else kmax
    hop=240; rows=[]
    for k in range(0,nb):
        a=c0+k*P; b=c0+(k+1)*P
        s0=max(0,int((a-0.5)*sr)); seg=x[s0:int((b+0.5)*sr)]
        H,Pp=librosa.effects.hpss(seg,margin=2.0)
        SH=np.abs(librosa.stft(H,n_fft=8192,hop_length=hop))**2; SP=np.abs(librosa.stft(Pp,n_fft=8192,hop_length=hop))**2
        f=librosa.fft_frequencies(sr=sr,n_fft=8192); ts=s0/sr+np.arange(SH.shape[1])*hop/sr
        m=(ts>=a)&(ts<b)
        def e(S,lo,hi): return db(S[(f>=lo)&(f<hi)][:,m].sum()/max(m.sum(),1))
        rows.append(dict(k=k,t=a,H=e(SH,200,1500),Pm=e(SP,200,1500),mel=e(SH,300,4000),mh=e(SH,1500,4000),hh=e(SH,4000,12000),perc=e(SP,200,4000),low=e(SH,20,150)+0))
    mel_ref=np.percentile([r['mel'] for r in rows],75)
    mh_ref=np.percentile([r['mh'] for r in rows],75); hh_ref=np.percentile([r['hh'] for r in rows],75)
    rhy_ref=np.percentile([max(r['perc'],r['low']) for r in rows],50)
    for r in rows:
        r['ton']=r['H']-r['Pm']
        r['tonal']=(r['ton']>TONAL_THR) or (r['mh']>mh_ref-MEL_THR) or (r['hh']>hh_ref-12.0)   # humming: tonal low-mids; fiddle/melody: upper-mid and >4k harmonics
        r['rhy']=max(r['perc'],r['low'])>rhy_ref-12
    byk={r['k']:r for r in rows}
    res={}
    for L in (16,8):
        cands=[]
        for s in range(phrase_off,nb-L+1, phrase_len//2 if L==8 else phrase_len):
            seg=[byk[k] for k in range(s,s+L) if k in byk]
            if len(seg)<L: continue
            clean=all((not r['tonal']) and r['rhy'] for r in seg)
            cands.append(dict(start=s,len=L,clean=clean,ton=float(np.mean([r['ton'] for r in seg])),melvl=float(np.mean([r['mel'] for r in seg])),ntonal=int(sum(r['tonal'] for r in seg))))
        res[L]=cands
    pick=None
    for L in (16,8):
        ok=[c for c in res[L] if c['clean']]
        if ok: pick=min(ok,key=lambda c:c['melvl']); break
    print('==',label,'melodic ref %.1f, rhythm ref %.1f'%(mel_ref,rhy_ref))
    print('beat tonality (H-P 200-1500 dB), T=tonal:')
    line=[]
    for r in rows:
        line.append('%d:%.0f%s'%(r['k'],r['ton'],'T' if r['tonal'] else ''))
    print(' '.join(line))
    for L in (16,8):
        print(' %d-beat candidates:'%L, ', '.join('%d-%d %s ton %+.1f (%d tonal beats) mel %.1f'%(c['start'],c['start']+c['len'],'CLEAN' if c['clean'] else 'no',c['ton'],c['ntonal'],c['melvl']) for c in res[L] if c['start']>=100 or label.startswith('B')))
    print(' PICK:',pick)
    return rows,res,pick
if __name__=='__main__':
    detect(glob.glob('../src/15_*.wav')[0],glob.glob('../grid_15_*.json')[0],4,label='A Trelur')
    detect(glob.glob('../src/04_*.wav')[0],glob.glob('../grid_04_*.json')[0],0,label='B Varden brenn')
