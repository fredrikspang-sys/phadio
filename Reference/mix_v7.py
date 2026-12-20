import numpy as np, soundfile as sf, json, glob, subprocess, os
from scipy.signal import butter, sosfiltfilt, resample_poly
SR=48000
RA=json.load(open(glob.glob('../grid_15_*.json')[0])); RB=json.load(open(glob.glob('../grid_04_*.json')[0]))
PA,cA=RA['P'],RA['c0']; PB,cB=RB['P'],RB['c0']
A,_=sf.read(glob.glob('../src/15_*.wav')[0],dtype='float64'); B,_=sf.read(glob.glob('../src/04_*.wav')[0],dtype='float64')
gA=lambda k: cA+k*PA; gB=lambda k: cB+k*PB
a0=int(round(gA(116)*SR))                 # mix t=0 (same start as v5)
LK0,LK1=188,196                            # loop chosen by loop_detect.py (2 bars, beats 188-196)
LB=LK1-LK0
Ls=int(round(gA(LK0)*SR)); L=int(round(LB*PA*SR)); Le=Ls+L
x0=int(round(gA(LK0-4)*SR))               # 1 bar pre-roll for R3
m_TR=Ls-a0; T_R=m_TR/SR
RAMP_BEATS=32; END_J=56
# ---------- A loop input (full band, natural rhythm-only bars 180-196), sample-exact repeats, 5 ms seams
npass=int(os.environ.get('NPASS','7'))
parts=[A[x0:Le]]
for k in range(npass-1): parts.append(A[Ls:Le])
parts.append(A[Ls:Ls+int(round(4*PA*SR))+SR])  # tail pad
X=np.vstack(parts)
seams=[Le-x0+k*L for k in range(npass)]
h=120
for s in seams:
    idx=np.arange(s-h,s+h); u=(idx-(s-h)+0.5)/(2*h)
    nat=A[Ls+L+(idx-s)]; lop=A[Ls+(idx-s)]
    X[idx]=nat*np.cos(0.5*np.pi*u)[:,None]+lop*np.sin(0.5*np.pi*u)[:,None]
def in_smp(j):
    if j<LB: return int(round(gA(LK0+j)*SR))-x0
    p=j//LB; w=j%LB
    return (Le-x0)+(p-1)*L+int(round(gA(LK0+w)*SR))-Ls
def smooth(u): return u*u*(3-2*u)
def out_t(j):   # mix seconds of A loop beat j (j=0 at T_R)
    if j<=0: return T_R+j*PA
    jj=np.linspace(0,min(j,RAMP_BEATS),4001)
    per=PA+(PB-PA)*smooth(jj/RAMP_BEATS)
    t=T_R+np.trapezoid(per,jj)
    if j>RAMP_BEATS: t+=(j-RAMP_BEATS)*PB
    return t
o0=out_t(-4)
js=list(range(-4,END_J+1))
mp=[(in_smp(j), int(round((out_t(j)-o0)*SR))) for j in js]
with open('map_A.txt','w') as f:
    for a,b in mp: f.write('%d %d\n'%(a,b))
sf.write('A_loop_in.wav',X,SR,subtype='FLOAT')
ratio=(mp[-1][1])/(mp[-1][0])
r=subprocess.run(['rubberband','-q','-3','--centre-focus','-M','map_A.txt','-t','%.8f'%ratio,'A_loop_in.wav','A_loop_r3.wav'],capture_output=True,text=True)
print('rubberband rc',r.returncode,r.stderr.strip()[-200:])
Ar,_=sf.read('A_loop_r3.wav',dtype='float64')
# latency: correlate pre-roll region (ratio 1) with input
seg=slice(int(0.2*SR),int(3.2*SR))
xi=X[seg,0]; best=None
for lag in range(-600,601):
    y=Ar[seg.start+lag:seg.stop+lag,0]
    c=np.dot(xi,y)/np.sqrt(np.dot(xi,xi)*np.dot(y,y))
    if best is None or c>best[1]: best=(lag,c)
LAT=best[0]; print('R3 lag %d samples (corr %.4f)'%best)
# null at ratio 1 region
d=X[seg]-Ar[seg.start+LAT:seg.stop+LAT]
print('pre-roll null vs input: %.1f dB'%(10*np.log10(np.mean(d**2)/np.mean(X[seg]**2))))
mo=int(round(o0*SR))
N_A=mo+len(Ar)-max(LAT,0)
# ---------- timeline
tB0=out_t(RAMP_BEATS); tSW=out_t(RAMP_BEATS+16)
BSHIFT=int(os.environ.get('BSHIFT','0'))
mB0=int(round(tB0*SR))-int(round(gB(0)*SR))+BSHIFT   # mix sample of B source sample 0 (+ measured onset alignment)
b_end_src=int(round(123.630*SR))
N=mB0+b_end_src
t=np.arange(N)/SR
# A track: original then R3 loop
Atrk=np.zeros((N,2))
Atrk[:m_TR]=A[a0:a0+m_TR]
Rpl=np.zeros((N,2)); n=min(N-mo, len(Ar)-LAT); Rpl[mo:mo+n]=Ar[LAT:LAT+n]
xa,xb=int(round((T_R-0.030)*SR)),int(round((T_R-0.010)*SR))   # 20 ms equal-gain crossfade just before the downbeat
w=np.clip((np.arange(N)-xa)/(xb-xa),0,1)
Aorig=np.zeros((N,2)); Aorig[:m_TR+SR]=A[a0:a0+m_TR+SR]
Atrk=Aorig*(1-w)[:,None]+Rpl*w[:,None]
lp=butter(2,200.0,'low',fs=SR,output='sos')
def split(x): lo=sosfiltfilt(lp,x,axis=0); return lo,x-lo
def rc(t,a,b,g0,g1):
    u=np.clip((t-a)/(b-a),0,1); return g0+(g1-g0)*(0.5-0.5*np.cos(np.pi*u))
sw=0.25*PB
def ep_out(t,a,b): u=np.clip((t-a)/(b-a),0,1); return np.cos(0.5*np.pi*u)
def ep_in(t,a,b): u=np.clip((t-a)/(b-a),0,1); return np.sin(0.5*np.pi*u)
# B track (native, never stretched)
Btrk=np.zeros((N,2)); Btrk[mB0:mB0+b_end_src]=B[:b_end_src]
Alo,Arest=split(Atrk); Blo,Brest=split(Btrk)
# bass level match: A low in last bar before swap vs B low first bar after swap (20-150 Hz)
bp=butter(4,[20,150],'band',fs=SR,output='sos')
def lvl(x,a,b): y=sosfiltfilt(bp,x[int(a*SR):int(b*SR)].mean(1)); return 20*np.log10(np.sqrt(np.mean(y**2)))
la=lvl(Alo,tSW-4*PB,tSW); lb=lvl(Blo,tSW,tSW+4*PB); lb2=lvl(Blo,tSW+4*PB,tSW+8*PB)
la_prev=lvl(Alo,tSW-8*PB,tSW-4*PB)
GA=float(os.environ.get('GA','0'))
GMATCH=float(np.clip(lb-la-GA,-3,8))
print('bass A last bar %.1f (bar before %.1f), B first bar %.1f, B second bar %.1f -> A low ride %+.1f dB'%(la,la_prev,lb,lb2,GMATCH))
A_lo=rc(t,tSW-6*PB,tSW-4*PB,1.0,10**(GMATCH/20))*ep_out(t,tSW-sw/2,tSW+sw/2)
# v7: Trelur's mids/highs (>200 Hz) are killed fast, finishing on Varden brenn's beat 4 (before its first melodic note, beat 5)
tBk=lambda k: (mB0+gB(k)*SR)/SR
tK1=tBk(4.0); tK0=tBk(3.0)
A_rest=rc(t,tK0,tK1,1.0,0.0)**2   # cosine-squared: fast, smooth
gfad=rc(t,tB0-4*PB,tB0,1.0,10**(GA/20))    # A fader ride before B enters (headroom)
Aout=(Alo*A_lo[:,None]+Arest*A_rest[:,None])*gfad[:,None]
nA_exact=xa
Aout[:nA_exact]=Atrk[:nA_exact]
Aout[int((tSW+sw/2)*SR)+2:]=0
B_lo=np.where(t<tSW-sw/2,0.0,ep_in(t,tSW-sw/2,tSW+sw/2))
Bout=Blo*B_lo[:,None]+Brest
nB_exact=int(np.ceil((tSW+sw/2)*SR))+48
Bout[nB_exact:]=Btrk[nB_exact:]
Bout[:mB0]=0
fo=int(0.5*SR); Bout[-fo:]*=np.linspace(1,0,fo)[:,None]
out=Aout+Bout
np.save('mix_v7_float.npy',out); sf.write('mix_v7_float.wav',out,SR,subtype='FLOAT')
np.save('A_contrib_v7.npy',Aout); np.save('B_contrib_v7.npy',Bout)
tp=lambda x: 20*np.log10(np.abs(resample_poly(x,4,1,axis=0)).max())
info=dict(tK0=tK0,tK1=tK1,BSHIFT=BSHIFT,a0=a0,Ls=Ls,Le=Le,L=L,x0=x0,LAT=LAT,T_R=T_R,seams_mix=[(o0*SR+(s- (in_smp(-4)))) for s in seams],tB0=tB0,tSW=tSW,mB0=mB0,N=N,nA_exact=nA_exact,nB_exact=nB_exact,GMATCH=GMATCH,GA=GA,PA=PA,PB=PB,
  LK0=LK0,beat_out={j:out_t(j) for j in [0,8,16,24,32,40,48]})
json.dump(info,open('v7_info.json','w'),indent=1,default=float)
print('T_R %.3f, B in (B k0) %.3f, swap %.3f, B exact from %.3f, N %.3f s'%(T_R,tB0,tSW,nB_exact/SR,N/SR))
print('loop seams (input) -> mix approx:',[round(out_t(LB*(k+1)),3) for k in range(npass-1)])
print('peak %.2f dBFS; TP overlap %.2f dBTP; TP all %.2f'%(20*np.log10(np.abs(out).max()),tp(out[int((T_R-2)*SR):int((tSW+4)*SR)]),tp(out)))
