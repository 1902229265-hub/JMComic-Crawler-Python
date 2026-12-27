import onnx,numpy as np
from onnx import numpy_helper as nh,helper as h
import sys
m=onnx.load(sys.argv[1])
nodes=[]
for j,i in enumerate(m.graph.initializer[:]):
 a=nh.to_array(i)
 if a.dtype!=np.float32 or a.ndim<2 or a.size<4096: continue
 name=i.name
 k='quant'+str(j)
 axis=0
 s=np.maximum(abs(a).reshape(len(a),-1).max(1)/127,1e-12).astype('float32')
 q=np.rint(a/s.reshape((-1,)+(1,)*(a.ndim-1))).astype('int8')
 m.graph.initializer.remove(i)
 m.graph.initializer.extend([nh.from_array(q,k),nh.from_array(s,k+'s'),nh.from_array(np.zeros(len(a),'int8'),k+'z')])
 nodes.append(h.make_node('DequantizeLinear',[k,k+'s',k+'z'],[name],axis=0))
for node in nodes:m.graph.node.insert(0,node)
onnx.checker.check_model(m)
onnx.save(m,sys.argv[2])
