# Turns a clip into what the phone would hand the ball code: grey pictures, ball spots, people, sound.
import sys,os,subprocess,numpy as np,openvino as ov,json
sys.path.insert(0,'/tmp/ball'); import torch; from conv import Net
src,out,start,secs=sys.argv[1],sys.argv[2],float(sys.argv[3]),float(sys.argv[4]); os.makedirs(out,exist_ok=True); D='/home/claude/whose-point/web/public/models/'
C=ov.Core(); ball=C.compile_model(D+'ball.xml','CPU'); pp=C.read_model(D+'people.xml'); pp.reshape([1,3,384,640]); pp=C.compile_model(pp,'CPU'); bm=C.read_model(D+'body.onnx'); body=C.compile_model(bm,'CPU')
W,H=1280,720
p=subprocess.Popen(['ffmpeg','-v','error','-ss',str(start),'-t',str(secs),'-i',src,'-vf',f'fps=30,scale={W}:{H}:force_original_aspect_ratio=decrease,pad={W}:{H}:(ow-iw)/2:(oh-ih)/2,format=rgb24','-f','rawvideo','-'],stdout=subprocess.PIPE)
F=[]
while True:
    b=p.stdout.read(W*H*3)
    if len(b)<W*H*3: break
    F.append(np.frombuffer(b,np.uint8).reshape(H,W,3))
from PIL import Image
M=np.array([.485,.456,.406],np.float32);S=np.array([.229,.224,.225],np.float32)
def small(f,w,h): return np.asarray(Image.fromarray(f).resize((w,h),Image.BOX if w<f.shape[1] else Image.BILINEAR))
X=[((small(f,512,288)/255.-M)/S).transpose(2,0,1).astype(np.float32) for f in F]
from scipy import ndimage as nd
rows=[]
for i in range(0,len(F)-2,3):
    h=ball(np.concatenate(X[i:i+3])[None])[0][0]
    for k in range(3):
        L,n=nd.label(h[k]>.2,np.ones((3,3))); sp=[]
        for j in range(1,n+1):
            m=L==j; v=h[k][m]; y,x=np.nonzero(m); s=v.sum(); sp.append([(v*x).sum()/s/512+.5/512,(v*y).sum()/s/288+.5/288,float(s),float(v.max())])
        sp.sort(key=lambda q:-q[2]); rows.append((i+k,sp[:6]))
ppl=[]
for i in range(0,len(F),3):
    a=pp((small(F[i],640,384)/255.).transpose(2,0,1)[None].astype(np.float32)); o=[a[q] for q in range(len(a))]; L=max(o,key=lambda q:q.size); B=min(o,key=lambda q:q.size); L=L.reshape(B.size//4,-1); B=B.reshape(-1,4); c=1/(1+np.exp(-L[:,0])); keep=[]
    for j in np.argsort(-c):
        if c[j]<.35: break
        x,y,w,h=B[j]; b=(x-w/2,y-h/2,x+w/2,y+h/2)
        if all((max(0,min(b[2],k[2])-max(b[0],k[0]))*max(0,min(b[3],k[3])-max(b[1],k[1])))<.65*min(w*h,(k[2]-k[0])*(k[3]-k[1])) for k in keep): keep.append(b)
    P=[]
    for b in keep[:8]:
        hh=(b[3]-b[1])*H; sd=max(hh*1.3,(b[2]-b[0])*W*1.1); cx,cy=(b[0]+b[2])/2*W,(b[1]+b[3])/2*H; x0,y0=cx-sd/2,cy-sd/2
        im=np.asarray(Image.fromarray(F[i]).crop((int(x0),int(y0),int(x0+sd),int(y0+sd))).resize((256,256),Image.BILINEAR))/255.; r=body(im[None].astype(np.float32)); r=[r[q].ravel() for q in range(len(r))]; J=next(q for q in r if q.size==195).reshape(39,5); sig=lambda z:1/(1+np.exp(-z))
        g=lambda k:((x0+J[k,0]/256*sd)/W,(y0+J[k,1]/256*sd)/H,float(sig(J[k,3])))
        P.append(dict(feet=[(g(27)[0]+g(28)[0])/2,(g(27)[1]+g(28)[1])/2] if min(g(27)[2],g(28)[2])>.3 else [(b[0]+b[2])/2,b[3]],hands=[g(k)[:2] for k in (15,16) if g(k)[2]>.3],tall=b[3]-b[1]))
    ppl.append((i,P))
with open(out+'/clip.txt','w') as f:
    for i,sp in rows: f.write(f"s {i} "+" ".join(f"{q:.5f}" for s in sp for q in s)+"\n")
    for i,P in ppl:
        for q in P: f.write(f"p {i} {q['feet'][0]:.5f} {q['feet'][1]:.5f} {q['tall']:.5f} "+" ".join(f"{z:.5f}" for h in q['hands'] for z in h)+"\n")
g=np.stack([small(f,960,540)@np.array([.299,.587,.114]) for f in F[::12]]).astype(np.uint8); g.tofile(out+'/grey.raw')
subprocess.run(['ffmpeg','-v','error','-y','-ss',str(start),'-t',str(secs),'-i',src,'-ac','1','-ar','16000','-f','f32le',out+'/sound.f32'])
print(len(F),'pictures',sum(1 for r in rows if r[1]),'with a spot',sum(len(p[1]) for p in ppl),'people')
