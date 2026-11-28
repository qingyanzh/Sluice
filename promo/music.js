// Original score, synthesized: 100 BPM, 97 s, 48 kHz stereo
const fs=require('fs');
const SR=48000,DUR=97,N=SR*DUR;
const L=new Float32Array(N),R=new Float32Array(N);
const BEAT=0.6,BAR=2.4;
const mtof=m=>440*Math.pow(2,(m-69)/12);
let seed=1;const rnd=()=>{seed=(seed*1664525+1013904223)>>>0;return seed/4294967296};
const clamp=(x,a,b)=>Math.min(b,Math.max(a,x));
const P=(t,a,b)=>clamp((t-a)/(b-a),0,1);
// progression (2 bars each): Fmaj9, Am7(add11), Dm9, Bbmaj9(#11)
const CH=[[41,53,57,60,64,67],[45,52,57,60,64,67],[38,50,57,60,64,65],[46,53,57,62,65,69]];
const chordAt=t=>CH[Math.floor(t/(BAR*2))%4];
// section energy
function energy(t){ // 0..1
  if(t<7) return 0.15+0.15*P(t,0,7);
  if(t<10.4) return 0.35;
  if(t<14.6) return 0.55;
  if(t<81) return 0.8;
  if(t<88) return 0.95;
  return 0.6*(1-P(t,93,97));
}
// ---- pad: detuned saws, one-pole LP, per-chord crossfade
{
  const det=[-0.11,0,0.09];
  const ph={};
  let lpL=0,lpR=0;
  for(let i=0;i<N;i++){
    const t=i/SR;
    const ci=Math.floor(t/(BAR*2));const lt=t-ci*BAR*2;
    const ch=CH[ci%4],prev=CH[(ci+3)%4];
    const xf=clamp(lt/0.8,0,1);
    let sL=0,sR=0;
    const voice=(notes,g)=>{notes.forEach((m,k)=>{det.forEach((d,j)=>{const key=m+'_'+j;const f=mtof(m+d);ph[key]=((ph[key]||rnd())+f/SR)%1;const v=(2*ph[key]-1)*g*(m<48?0.9:0.55);if(j===0)sL+=v;else if(j===2)sR+=v;else{sL+=v*.5;sR+=v*.5}})})};
    voice(ch,xf);if(xf<1)voice(prev,1-xf);
    const e=energy(t);
    const cut=300+2600*e+500*Math.sin(t*0.35);
    const a=1-Math.exp(-2*Math.PI*cut/SR);
    lpL+=a*(sL-lpL);lpR+=a*(sR-lpR);
    let g=0.035*(0.5+0.5*e);
    if(t<0.5)g*=t/0.5;
    L[i]+=lpL*g;R[i]+=lpR*g;
  }
}
// ---- sub bass on beats 1 and 3 from 14.6
function addTone(t0,f0,f1,dur,amp,pan=0,type='sin',decay=6){
  const s=Math.floor(t0*SR),n=Math.floor(dur*SR);let ph=0;
  for(let k=0;k<n&&s+k<N;k++){const tt=k/SR;const f=f1+(f0-f1)*Math.exp(-tt*decay*4);ph+=2*Math.PI*f/SR;
    let v=type==='sin'?Math.sin(ph):type==='tri'?(2/Math.PI)*Math.asin(Math.sin(ph)):Math.sin(ph)+0.3*Math.sin(2*ph);
    const env=Math.min(1,tt/0.004)*Math.exp(-tt*decay);v*=env*amp;
    if(s+k>=0){L[s+k]+=v*(1-pan)*0.5*2*0.5+v*0.5*(pan<0?-pan:0);R[s+k]+=v*0.5+v*0.5*(pan>0?pan:0)}}
}
for(let t=14.6;t<88.4;t+=BEAT){
  const b=Math.round((t-14.6)/BEAT)%4;
  const e=energy(t);
  // kick
  addTone(t,140,48,0.45,0.55*e,0,'sin',9);
  // bass root
  if(b===0||b===2){const ch=chordAt(t);addTone(t,mtof(ch[0]-12),mtof(ch[0]-12),BEAT*1.8,0.16*e,0,'warm',2.2)}
}
// ---- hats (noise, high-passed) on off-beats from 24.4
{ for(let t=24.4+BEAT/2;t<81;t+=BEAT/2){const strong=Math.round((t-24.4)/(BEAT/2))%2===1;
   const s=Math.floor(t*SR),n=Math.floor(0.06*SR);let hp=0,prev=0;const pan=strong?0.3:-0.3;
   for(let k=0;k<n;k++){const x=rnd()*2-1;hp=0.6*(hp+x-prev);prev=x;const v=hp*Math.exp(-k/SR*70)*(strong?0.05:0.025);L[s+k]+=v*(1-pan);R[s+k]+=v*(1+pan)}}}
// ---- arpeggio plucks (16ths) with ping-pong delay, 14.6–88
const arp=new Float32Array(N);
{const pat=[2,3,4,5,4,3,2,5,3,4,5,3,2,4,3,5];
 for(let t=14.6,k=0;t<88;t+=BEAT/4,k++){const ch=chordAt(t);const m=ch[pat[k%16]]+12;const e=energy(t);
   const s=Math.floor(t*SR),n=Math.floor(0.5*SR);let ph=0;const f=mtof(m);const acc=(k%4===0)?1:0.65;
   for(let j=0;j<n&&s+j<N;j++){const tt=j/SR;ph+=2*Math.PI*f/SR;arp[s+j]+=(Math.sin(ph)+0.25*Math.sin(2*ph)+0.08*Math.sin(3*ph))*Math.exp(-tt*9)*Math.min(1,tt/0.002)*0.05*e*acc}}
 const dl=Math.floor(BEAT*0.75*SR);const dL=new Float32Array(N),dR=new Float32Array(N);
 for(let i=0;i<N;i++){const inL=arp[i]+(i>=dl?dR[i-dl]*0.45:0);const inR=(i>=dl?dL[i-dl]*0.45:0);dL[i]=inL;dR[i]=inR;L[i]+=arp[i]*0.8+dL[i]*0.5;R[i]+=arp[i]*0.8+dR[i]*0.55}}
// ---- riser 7.6 -> 10.4, impact 10.4 (glyph), small hits at scene cuts
{let lp=0;for(let t=7.6;t<10.4;t+=1/SR){const i=Math.floor(t*SR);const k=P(t,7.6,10.4);const cut=200+6000*k*k;const a=1-Math.exp(-2*Math.PI*cut/SR);lp+=a*((rnd()*2-1)-lp);const v=lp*0.12*k*k;L[i]+=v;R[i]+=v}}
addTone(10.4,90,38,2.6,0.75,0,'sin',2.2);
{const s=Math.floor(10.4*SR);for(let k=0;k<SR*1.2;k++){const v=(rnd()*2-1)*Math.exp(-k/SR*5)*0.06;L[s+k]+=v;R[s+k]+=v}}
// shimmer bell on logo + outro
function bell(t,m,amp){addTone(t,mtof(m),mtof(m),3,amp,0.2,'sin',1.2);addTone(t,mtof(m+19),mtof(m+19),2,amp*.3,-0.2,'sin',2)}
[[11.0,72],[11.3,76],[11.6,79],[12.4,84],[89.4,72],[89.7,77],[90.0,81],[90.3,84]].forEach(([t,m])=>bell(t,m,0.1));
[14.6,24.4,35,43,53,64,72,81,88].forEach(t=>{const s=Math.floor((t-0.9)*SR);let lp=0;for(let k=0;k<0.9*SR;k++){const x=k/(0.9*SR);const a=1-Math.exp(-2*Math.PI*(300+5000*x*x)/SR);lp+=a*((rnd()*2-1)-lp);const v=lp*0.05*x*x;L[s+k]+=v;R[s+k]+=v}});
// ---- reverb (Schroeder) on full mix, light
function reverb(x){const combs=[1557,1617,1491,1422,1277,1356].map(d=>Math.floor(d*SR/44100));const out=new Float32Array(N);
 for(const d of combs){const buf=new Float32Array(d);let idx=0,f=0;for(let i=0;i<N;i++){const y=buf[idx];f=y*0.8+f*0.2;buf[idx]=x[i]+f*0.84;out[i]+=y;idx=(idx+1)%d}}
 for(const d of [225,556,441].map(d=>Math.floor(d*SR/44100))){const buf=new Float32Array(d);let idx=0;for(let i=0;i<N;i++){const b=buf[idx];const y=-out[i]+b;buf[idx]=out[i]+b*0.5;out[i]=y;idx=(idx+1)%d}}
 return out}
const rL=reverb(L),rR=reverb(R);
let peak=0;for(let i=0;i<N;i++){L[i]=L[i]+rL[i]*0.07;R[i]=R[i]+rR[i]*0.07;const t=i/SR;const g=Math.min(1,t/0.3)*(1-P(t,95.2,97));L[i]=Math.tanh(L[i]*1.3*g);R[i]=Math.tanh(R[i]*1.3*g);peak=Math.max(peak,Math.abs(L[i]),Math.abs(R[i]))}
const norm=0.89/peak;
const buf=Buffer.alloc(44+N*4);buf.write('RIFF',0);buf.writeUInt32LE(36+N*4,4);buf.write('WAVEfmt ',8);buf.writeUInt32LE(16,16);buf.writeUInt16LE(1,20);buf.writeUInt16LE(2,22);buf.writeUInt32LE(SR,24);buf.writeUInt32LE(SR*4,28);buf.writeUInt16LE(4,32);buf.writeUInt16LE(16,34);buf.write('data',36);buf.writeUInt32LE(N*4,40);
for(let i=0;i<N;i++){buf.writeInt16LE(Math.round(L[i]*norm*32767),44+i*4);buf.writeInt16LE(Math.round(R[i]*norm*32767),46+i*4)}
fs.writeFileSync('score.wav',buf);console.log('peak',peak.toFixed(3));
