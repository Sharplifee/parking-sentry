import xml.etree.ElementTree as E, numpy as np, torch, torch.nn.functional as F, sys
D='/home/claude/whose-point/web/public/models/'
r=E.parse(D+'ball.xml').getroot(); B=open(D+'ball.bin','rb').read()
T={'f32':np.float32,'i64':np.int64,'i8':np.int8}
L={l.get('id'):l for l in r.find('layers')}; I={}
for e in r.find('edges'): I.setdefault(e.get('to-layer'),{})[int(e.get('to-port'))]=(e.get('from-layer'),int(e.get('from-port')))
def ins(i): return [I[i][k][0] for k in sorted(I.get(i,{}))]
const={}
def C(i):
    if i in const: return const[i]
    l=L[i];d=l.find('data');t=l.get('type')
    if t=='Const':
        sh=[int(x) for x in d.get('shape').split(',') if x.strip()]; v=np.frombuffer(B,T[d.get('element_type')],count=int(d.get('size'))//T[d.get('element_type')]().nbytes,offset=int(d.get('offset'))).reshape(sh)
    elif t=='Convert': v=C(ins(i)[0]).astype(np.float32)
    elif t=='Subtract': v=C(ins(i)[0])-C(ins(i)[1])
    elif t=='Multiply': v=C(ins(i)[0])*C(ins(i)[1])
    else: raise KeyError(t)
    const[i]=v; return v
def isc(i):
    try: C(i); return True
    except KeyError: return False
# bias: Reshape(const bias, shape)
def bias(i):
    l=L[i]
    if l.get('type')=='Reshape' or l.get('type')=='Broadcast':
        return bias(ins(i)[0])
    return C(i)
def hasbias(i):
    try: return bias(i)
    except Exception: return None
order=[l.get('id') for l in r.find('layers')]
class Net(torch.nn.Module):
    def __init__(s):
        super().__init__(); s.prog=[]; used=set()
        for i in order:
            l=L[i];t=l.get('type');q=ins(i);d=l.find('data')
            if t=='Parameter': s.inp=i
            elif t=='Convolution':
                w=torch.tensor(np.array(C(q[1]),dtype=np.float32)); s.register_buffer('w'+i,w); st=[int(x) for x in d.get('strides').split(',')];p=[int(x) for x in d.get('pads_begin').split(',')];pe=[int(x) for x in d.get('pads_end').split(',')];assert p==pe and d.get('dilations').replace(' ','')=='1,1',(p,pe)
                s.prog.append(('conv',i,q[0],st,p))
            elif t=='Add':
                b=hasbias(q[1])
                if b is not None: s.register_buffer('b'+i,torch.tensor(np.array(b,dtype=np.float32).reshape(1,-1,1,1))); s.prog.append(('bias',i,q[0]))
                else: s.prog.append(('add',i,q[0],q[1]))
            elif t=='ReLU': s.prog.append(('relu',i,q[0]))
            elif t=='Sigmoid': s.prog.append(('sig',i,q[0]))
            elif t=='FakeQuantize':
                s.prog.append(('id',i,q[0]))
            elif t=='Interpolate':
                print(i,dict(d.attrib),[C(x) if isc(x) else L[x].get('type') for x in q[1:]],[p.text for p in l.find('output').iter('dim')]); s.prog.append(('up',i,q[0],int(round(float([C(x) for x in q[1:] if isc(x) and C(x).dtype==np.float32][0].ravel()[-1])))))
            elif t=='Concat' and False: pass
            elif t=='Result': s.out=q[0]
    def forward(s,x):
        v={s.inp:x}
        for p in s.prog:
            k,i,a=p[:3]
            if a not in v: raise KeyError((p,L[a].get('type')))
            if k=='conv': v[i]=F.conv2d(v[a],getattr(s,'w'+i),stride=p[3],padding=p[4])
            elif k=='bias': v[i]=v[a]+getattr(s,'b'+i)
            elif k=='add': v[i]=v[a]+v[p[3]]
            elif k=='relu': v[i]=torch.relu(v[a])
            elif k=='sig': v[i]=torch.sigmoid(v[a])
            elif k=='id': v[i]=v[a]
            elif k=='up': v[i]=F.interpolate(v[a],scale_factor=p[3],mode='nearest')
        return v[s.out]
if __name__=='__main__':
    n=Net().eval(); print(len(n.prog)); 
    import openvino as ov; m=ov.Core().compile_model(D+'ball.xml','CPU')
    # a made-up scene: plain court with a small bright moving ball
    rng=np.random.default_rng(0); worst=0
    M=np.array([.485,.456,.406]);S=np.array([.229,.224,.225])
    for t in range(6):
        base=np.zeros((288,512,3))+[60,110,140]+rng.normal(0,4,(288,512,3)); fr=[]; px,py=rng.uniform(60,400),rng.uniform(60,200);vx,vy=rng.uniform(-9,9),rng.uniform(-6,6)
        for k in range(3):
            im=base.copy(); yy,xx=np.mgrid[:288,:512]; g=np.exp(-((xx-px-vx*k)**2+(yy-py-vy*k)**2)/(2*1.6**2))[...,None]; im=im*(1-g)+np.array([220,240,90])*g; fr.append(((im/255-M)/S).transpose(2,0,1))
        x=np.concatenate(fr)[None].astype(np.float32); a=m(x)[0]; b=n(torch.tensor(x)).detach().numpy()
        pa=[np.unravel_index(a[0,k].argmax(),(288,512)) for k in range(3)];pb=[np.unravel_index(b[0,k].argmax(),(288,512)) for k in range(3)]
        print('truth',[(round(py+vy*k),round(px+vx*k)) for k in range(3)],'ov',[tuple(map(int,p)) for p in pa],a[0].max(axis=(1,2)).round(2),'torch',[tuple(map(int,p)) for p in pb],b[0].max(axis=(1,2)).round(2),'maxdiff',abs(a-b).max().round(3))
