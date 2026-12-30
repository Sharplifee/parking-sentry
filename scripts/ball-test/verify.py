import sys; sys.path.insert(0,'/tmp/ball')
import numpy as np, torch, torch.nn.functional as F, coremltools as ct, subprocess
from coremltools.converters.mil.frontend.milproto.load import load
from coremltools.proto import Model_pb2
P='/home/claude/parking-sentry/Sources/MotionSentry/ML/BallFinder.mlpackage'
spec=ct.utils.load_spec(P); prog=load(spec,spec.specificationVersion,P+'/Data/com.apple.CoreML/weights')
def run(X):
    env={}
    for f in prog.functions.values():
        for k,v in f.inputs.items(): env[v.name]=torch.tensor(X[k])
        def g(v): return env[v.name] if v.name in env else (torch.tensor(np.asarray(v.val).astype(np.float32) if np.asarray(v.val).dtype.kind=='f' else np.asarray(v.val)) if v.val is not None else None)
        for op in f.operations:
            t=op.op_type; o=op.outputs[0].name
            if t=='const': continue
            i=op.inputs
            if t=='cast': r=g(i['x'])
            elif t=='sub': r=g(i['x'])-g(i['y'])
            elif t=='mul': r=g(i['x'])*g(i['y'])
            elif t=='add': r=g(i['x'])+g(i['y'])
            elif t=='concat': r=torch.cat([g(q) for q in i['values']],int(i['axis'].val))
            elif t=='relu': r=torch.relu(g(i['x']))
            elif t=='sigmoid': r=torch.sigmoid(g(i['x']))
            elif t=='upsample_nearest_neighbor': r=F.interpolate(g(i['x']),scale_factor=(float(i['scale_factor_height'].val),float(i['scale_factor_width'].val)),mode='nearest')
            elif t=='conv':
                pt=i['pad_type'].val; pd=[int(q) for q in i['pad'].val] if pt=='custom' else [0]*4; assert pt in('custom','valid'),pt; assert int(i['groups'].val)==1 and set(i['dilations'].val)=={1}
                r=F.conv2d(F.pad(g(i['x']),(pd[2],pd[3],pd[0],pd[1])),g(i['weight']),None if i.get('bias') is None else g(i['bias']),stride=[int(q) for q in i['strides'].val])
            else: raise SystemExit('op '+t)
            env[o]=r
        return env[f.outputs[0].name].numpy()
import openvino as ov; m=ov.Core().compile_model('/home/claude/whose-point/web/public/models/ball.xml','CPU')
M=np.array([.485,.456,.406],np.float32).reshape(3,1,1);S=np.array([.229,.224,.225],np.float32).reshape(3,1,1)
r=subprocess.run(['ffmpeg','-v','error','-ss','3','-i','/tmp/court/tenniscourt-detector_AkaCoder404/images/infer_video_tennis.mp4','-frames:v','30','-vf','scale=512:288','-f','rawvideo','-pix_fmt','rgb24','-'],stdout=subprocess.PIPE).stdout
f=np.frombuffer(r,np.uint8).reshape(-1,288,512,3).transpose(0,3,1,2).astype(np.float32); same=0;n=0
for a in range(0,30,3):
    b=run({k:f[a+j][None] for j,k in enumerate(('first','second','third'))}); o=m(np.concatenate([(f[a+j]/255-M)/S for j in range(3)])[None])[0]
    for k in range(3):
        p,q=[np.unravel_index(z[0,k].argmax(),(288,512)) for z in (b,o)]; n+=1; same+=max(abs(p[0]-q[0]),abs(p[1]-q[1]))<=1; 
print('same spot within a pixel',same,'of',n,'last diff',abs(b-o).max())
