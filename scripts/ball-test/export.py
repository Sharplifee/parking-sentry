import sys; sys.path.insert(0,'/tmp/ball')
import numpy as np, coremltools as ct, torch
from coremltools.converters.mil import Builder as mb
from conv import Net
n=Net().eval(); W={k:v.numpy() for k,v in n.named_buffers()}
sh=(1,3,288,512)
@mb.program(input_specs=[mb.TensorSpec(shape=sh) for _ in range(3)], opset_version=ct.target.iOS17)
def prog(first,second,third):
    m=np.array([.485,.456,.406],np.float32).reshape(1,3,1,1)*255; d=1/(np.array([.229,.224,.225],np.float32).reshape(1,3,1,1)*255)
    v={n.inp:mb.concat(values=[mb.mul(x=mb.sub(x=q,y=m),y=d) for q in (first,second,third)],axis=1)}
    B={p[2]:p for p in n.prog if p[0]=='bias'}
    for p in n.prog:
        k,i,a=p[:3]
        if k=='conv':
            b=B.get(i); args={} if b is None else dict(bias=W['b'+b[1]].ravel())
            v[i]=mb.conv(x=v[a],weight=W['w'+i],strides=p[3],pad_type='custom',pad=[p[4][0]]*2+[p[4][1]]*2,**args)
        elif k=='bias': v[i]=v[a]
        elif k=='add': v[i]=mb.add(x=v[a],y=v[p[3]])
        elif k=='relu': v[i]=mb.relu(x=v[a])
        elif k=='sig': v[i]=mb.sigmoid(x=v[a],name='heat' if i==n.out else None)
        elif k=='id': v[i]=v[a]
        elif k=='up': v[i]=mb.upsample_nearest_neighbor(x=v[a],scale_factor_height=float(p[3]),scale_factor_width=float(p[3]))
    return mb.identity(x=v[n.out],name='heat') if v[n.out].name!='heat' else v[n.out]
if __name__=='__main__':
    im=lambda k:ct.ImageType(name=k,shape=sh,color_layout=ct.colorlayout.RGB)
    m=ct.convert(prog,inputs=[im('first'),im('second'),im('third')],outputs=[ct.TensorType(name='heat',dtype=np.float16)],minimum_deployment_target=ct.target.iOS17,compute_precision=ct.precision.FLOAT16,convert_to='mlprogram')
    m.short_description='Finds a small fast ball in three pictures in a row. WASB (MIT licence), trained on badminton.'; m.author='WASB, Tarashima et al.'; m.license='MIT'
    out='/home/claude/parking-sentry/Sources/MotionSentry/ML/BallFinder.mlpackage'; m.save(out); print(m.get_spec().description)
