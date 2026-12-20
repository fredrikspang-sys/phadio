import numpy as np, soundfile as sf, json
SR=48000; I=json.load(open('v7_info.json'))
F=np.load('mix_v7_float.npy'); N=len(F); t=np.arange(N)/SR
def ramp(t,a,b): return np.clip((t-a)/(b-a),0,1)
s0=I['nA_exact']/SR; s1=I['nB_exact']/SR
w=ramp(t,s0-0.05,s0)*(1-ramp(t,s1,s1+0.05))
fs=N/SR-0.5; w=np.maximum(w,ramp(t,fs-0.05,fs))
x=F*32768.0; rng=np.random.default_rng(20261217)
d=rng.random(x.shape)+rng.random(x.shape)-1.0
y=np.clip(np.floor(x+d*w[:,None]+0.5),-32768,32767).astype(np.int16)
sf.write('../out/mix_test_Trelur_og_langeleik_Varden_brenn_v7.wav',y,SR,subtype='PCM_16')
print('dithered share %.1f%%'%(100*np.mean(w>0)))
