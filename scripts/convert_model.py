"""ดาวน์โหลด HTDemucs (เฉพาะเสียงร้อง, MIT) แบบ ONNX fp16 แล้วแปลงเป็น fp32
เพื่อให้รันได้ทั้งบน CPU และ CoreML ของ ONNX Runtime
ใช้: python3 convert_model.py <out.onnx>"""
import sys, urllib.request, os
import numpy as np
import onnx
from onnx import numpy_helper, TensorProto

URL = "https://huggingface.co/monteslu/htdemucs-ft-webgpu/resolve/main/htdemucs_ft_vocals_safe16.onnx"
out = sys.argv[1]
src = "/tmp/htdemucs16.onnx"
if not os.path.exists(src):
    print("download", URL)
    urllib.request.urlretrieve(URL, src)
m = onnx.load(src)
g = m.graph

def fix_tensor(t):
    if t.data_type == TensorProto.FLOAT16:
        a = numpy_helper.to_array(t).astype(np.float32)
        t.CopyFrom(numpy_helper.from_array(a, t.name))

def walk(graph):
    for t in graph.initializer:
        fix_tensor(t)
    for n in graph.node:
        for at in n.attribute:
            if at.type == onnx.AttributeProto.TENSOR:
                fix_tensor(at.t)
            elif at.type == onnx.AttributeProto.TENSORS:
                for t in at.tensors:
                    fix_tensor(t)
            elif at.type == onnx.AttributeProto.GRAPH:
                walk(at.g)
            elif at.type == onnx.AttributeProto.GRAPHS:
                for sg in at.graphs:
                    walk(sg)
            if n.op_type in ("Cast", "CastLike") and at.name == "to" and at.i == TensorProto.FLOAT16:
                at.i = TensorProto.FLOAT
            if at.name in ("dtype", "output_dtype") and at.type == onnx.AttributeProto.INT and at.i == TensorProto.FLOAT16:
                at.i = TensorProto.FLOAT
    for vi in list(graph.input) + list(graph.output):
        tt = vi.type.tensor_type
        if tt.elem_type == TensorProto.FLOAT16:
            tt.elem_type = TensorProto.FLOAT
    del graph.value_info[:]

walk(g)
onnx.save(m, out)
print("inputs", [(i.name, [d.dim_value for d in i.type.tensor_type.shape.dim]) for i in g.input])
print("outputs", [(o.name, [d.dim_value for d in o.type.tensor_type.shape.dim]) for o in g.output])

# ตรวจว่ารันได้และไม่มี NaN
import onnxruntime as ort
s = ort.InferenceSession(out, providers=["CPUExecutionProvider"])
feeds = {}
for i in s.get_inputs():
    shape = [d if isinstance(d, int) else 1 for d in i.shape]
    feeds[i.name] = (np.random.RandomState(0).randn(*shape) * 0.1).astype(np.float32)
res = s.run(None, feeds)
for o, r in zip(s.get_outputs(), res):
    print("check", o.name, r.shape, r.dtype, "finite" if np.isfinite(r).all() else "NaN!")
    assert np.isfinite(r).all()
print("model size MB", os.path.getsize(out) / 1e6)
