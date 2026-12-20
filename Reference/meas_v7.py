import numpy as np, json, librosa
from scipy.signal import butter, sosfiltfilt, resample_poly
sr=48000
I6=json.load(open('../v6/v6_info.json')); I7=json.load(open('v7_info.json'))
C={v:(np.load('../%s/A_contrib_%s.npy'%(v,v)),np.load('../%s/B_contrib_%s.npy'%(v,v))) for v in ('v6','v7')}
hop=480
db=lambda v: 10*np.log10(v+1e-20)
def hb(x,t0,t1,lo,hi,harm=True):
    seg=x[int(t0*sr):int(t1*sr)].mean(1).astype(np.float32)
    if np.abs(seg).max()<1e-9: return -200.0
    if harm: seg=librosa.effects.hpss(seg,margin=2.0)[0]
    S=np.abs(librosa.stft(seg,n_fft=4096,hop_length=hop))**2; f=librosa.fft_frequencies(sr=sr,n_fft=4096)
    return db(S[(f>=lo)&(f<hi)].sum()/S.shape[1])
# window: 1:26-1:33 of each version -> compare at the equivalent musical point: v6 B entry 83.28, collision ~89 (5.7 s after B entry)
print('== collision window, harmonic energy ==')
for v,I in (('v6',I6),('v7',I7)):
    A,B=C[v]
    for lab,a,b in [('1:26-1:33 absolute',86,93),('B entry .. +4.5 s (B intro, rhythm)',I['tB0'],I['tB0']+4.5),('B +4.5 s .. +9.7 s (B melody, = v6 1:27.8-1:33)',I['tB0']+4.5,I['tB0']+9.7)]:
        r=[hb(A,a,b,200,1500),hb(A,a,b,300,4000),hb(A,a,b,4000,16000,False),hb(B,a,b,200,1500),hb(B,a,b,300,4000),hb(B,a,b,4000,16000,False)]
        print('%s %-48s %6.2f-%6.2f: A h200-1500 %6.1f A hmid %6.1f A >4k %6.1f | B h200-1500 %6.1f B hmid %6.1f B >4k %6.1f'%(v,lab,a,b,*r))
print('== melodic overlap between songs: 100 ms frames, harmonic 300-4k both active and within 6 dB ==')
def frames(x,t0,t1):
    y=x[int(t0*sr):int(t1*sr)].mean(1).astype(np.float32)
    S=np.abs(librosa.stft(y,n_fft=4096,hop_length=4800)); H,_=librosa.decompose.hpss(S,margin=2.0)
    f=librosa.fft_frequencies(sr=sr,n_fft=4096)
    return 10*np.log10((H[(f>=300)&(f<4000)]**2).sum(0)+1e-12)
for v,t0,t1 in (('v6',52,99),('v7',58,106)):
    A,B=C[v]; ha=frames(A,t0,t1); hb_=frames(B,t0,t1); n=min(len(ha),len(hb_)); ha,hb_=ha[:n],hb_[:n]
    ref=max(np.percentile(ha,90),np.percentile(hb_,90)); act=(ha>ref-20)&(hb_>ref-20)
    w6=act&(np.abs(ha-hb_)<=6); mel=w6&((ha>ref-8)|(hb_>ref-8))
    print('%s: within 6 dB %.1f s (at melodic level %.1f s); both active %.1f s'%(v,w6.sum()*0.1,mel.sum()*0.1,act.sum()*0.1))
# overlap including the 200-300 Hz humming band
def frames2(x,t0,t1):
    y=x[int(t0*sr):int(t1*sr)].mean(1).astype(np.float32)
    S=np.abs(librosa.stft(y,n_fft=4096,hop_length=4800)); H,_=librosa.decompose.hpss(S,margin=2.0)
    f=librosa.fft_frequencies(sr=sr,n_fft=4096)
    return 10*np.log10((H[(f>=200)&(f<1500)]**2).sum(0)+1e-12)
print('== overlap incl. humming band (harmonic 200-1500), window = B melody from B beat 4 to swap ==')
for v,I in (('v6',I6),('v7',I7)):
    A,B=C[v]; a=I['tB0']+3.4; b=I['tSW']
    ha=frames2(A,a,b); hbb=frames2(B,a,b); n=min(len(ha),len(hbb)); ha,hbb=ha[:n],hbb[:n]
    d=ha-hbb
    print('%s %.2f-%.2f s: A minus B (harmonic 200-1500) median %+.1f dB, max %+.1f dB; frames where A within 6 dB of B: %.1f s; within 12 dB: %.1f s'%(v,a,b,np.median(d),d.max(),0.1*np.sum(d>-6),0.1*np.sum(d>-12)))
print('== bass 20-150 Hz around swap ==')
bp=butter(4,[20,150],'band',fs=sr,output='sos')
def lv(x,a,b): y=sosfiltfilt(bp,x[int(a*sr):int(b*sr)].mean(1)); return 20*np.log10(np.sqrt(np.mean(y**2))+1e-12)
for v,I in (('v6',I6),('v7',I7)):
    A,B=C[v]; M=A+B; ts=I['tSW']; P=I['PB']
    bars=[lv(M,ts+k*4*P,ts+(k+1)*4*P) for k in range(-3,3)]
    print('%s swap %.2f s: bass per bar (3 before | 3 after): %s | step last half-bar->first half-bar %+.1f dB | TP +-2 s %.2f dBTP'%(v,ts,' '.join('%.1f'%b for b in bars),lv(M,ts,ts+2*P)-lv(M,ts-2*P,ts),20*np.log10(np.abs(resample_poly(M[int((ts-2)*sr):int((ts+2)*sr)],4,1,axis=0)).max())))
for v in ('v6','v7'):
    M=sum(C[v]); print('%s TP whole mix %.2f dBTP, sample peak %.2f dBFS'%(v,20*np.log10(np.abs(resample_poly(M,4,1,axis=0)).max()),20*np.log10(np.abs(M).max())))
