import numpy as np, soundfile as sf, json, glob
from scipy.signal import butter, sosfiltfilt
sr=48000; I=json.load(open('v7_info.json'))
A,_=sf.read(glob.glob('../src/15_*.wav')[0],dtype='int16'); B,_=sf.read(glob.glob('../src/04_*.wav')[0],dtype='int16')
q,_=sf.read('../out/mix_test_Trelur_og_langeleik_Varden_brenn_v7.wav',dtype='int16')
print(sf.info('../out/mix_test_Trelur_og_langeleik_Varden_brenn_v7.wav'))
ne=int(np.floor((I['nA_exact']/sr-0.05)*sr))
print('A bit-exact 0-%.3f s: differing %d'%(ne/sr,np.count_nonzero(A[I['a0']:I['a0']+ne]!=q[:ne])))
nb=int(np.ceil((I['nB_exact']/sr+0.05)*sr)); end=len(q)-int(0.6*sr)
seg=q[nb:end]; src=B[nb-I['mB0']:end-I['mB0']]
print('B bit-exact %.3f-%.3f s: differing %d'%(nb/sr,end/sr,np.count_nonzero(seg!=src)))
# B before swap: native timing, only low band removed -> compare >1 kHz with original
Bc=np.load('B_contrib_v7.npy'); Bf=sf.read(glob.glob('../src/04_*.wav')[0],dtype='float64')[0]
a=I['mB0']; s=int(I['tB0']*sr); e=int((I['tSW']-0.2)*sr)
hp=butter(4,1000,'high',fs=sr,output='sos')
x=sosfiltfilt(hp,Bc[s:e],axis=0); y=sosfiltfilt(hp,Bf[s-a:e-a],axis=0)
print('B before swap vs original >1 kHz: null %.1f dB (no stretch, same timing)'%(10*np.log10(np.mean((x-y)**2)/np.mean(y**2))))
