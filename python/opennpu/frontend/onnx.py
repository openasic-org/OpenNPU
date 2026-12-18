"""Full-parity ONNX (Opset 14-18) frontend lowering into the shared OpenNPU FrontendGraph & Canonicalizer.

Zero model specialization: lowers standard ONNX graphs (including direct `torch.onnx.export` outputs)
with compile-time constant subgraph folding, automatic `Conv + BatchNormalization` folding,
algebraic `Concat(Slice, Slice) -> roll` & `Slice(step=-1) -> flip` recognition, `TopK` /
`GatherElements` / `GlobalAveragePool` / `Resize(nearest)` / `Split` / `Slice` / `GroupNormalization` /
`LayerNormalization` / `RMSNormalization` / `Conv` (1D/2D/DW) / `Gemm` / `MatMul` / `Softmax` /
`Gelu` / `Silu` / `Sigmoid` / `Tanh` / `Erf` into the exact same `FrontendGraph` consumed by the
PyTorch (`torch.export`) frontend and shared canonicalizer.

Any genuinely unsupported ONNX op is preserved as an explicit `onnx.<OpType>` node so
`canonicalize_to_graph_ir` emits a structured `GapDiagnostic` and refuses silent CPU fallback.
"""

from __future__ import annotations

import math
from pathlib import Path
from typing import Any
import numpy as np
import onnx
from onnx import TensorProto, helper, numpy_helper, shape_inference

from opennpu.frontend.canonical import FrontendGraph, FrontendNode, contraction
from opennpu.frontend.ops import Diagnostic


def _tensor_metadata(model: onnx.ModelProto) -> tuple[dict[str, tuple[int, ...]], dict[str, int]]:
    try:
        inferred = shape_inference.infer_shapes(model)
    except Exception:
        inferred = model
    graph = inferred.graph
    shapes: dict[str, tuple[int, ...]] = {}
    types = {init.name: init.data_type for init in graph.initializer}
    for init in graph.initializer:
        shapes[init.name] = tuple(int(d) for d in init.dims)
    for vi in (*graph.input, *graph.value_info, *graph.output):
        tt = vi.type.tensor_type
        if tt.elem_type:
            types[vi.name] = tt.elem_type
        if not tt.HasField('shape'):
            continue
        if all(d.HasField('dim_value') and d.dim_value > 0 for d in tt.shape.dim):
            shapes[vi.name] = tuple(int(d.dim_value) for d in tt.shape.dim)
    return shapes, types


def _onnx_dtype_to_np(to_code: int):
    mapping = {
        TensorProto.FLOAT: np.float32,
        TensorProto.DOUBLE: np.float64,
        TensorProto.FLOAT16: np.float16,
        TensorProto.INT64: np.int64,
        TensorProto.INT32: np.int32,
        TensorProto.INT16: np.int16,
        TensorProto.INT8: np.int8,
        TensorProto.UINT8: np.uint8,
        TensorProto.BOOL: np.bool_,
    }
    if to_code not in mapping:
        raise ValueError(f'Unsupported constant Cast type {to_code}')
    return mapping[to_code]


def _fold_constant_node(
    kind: str,
    raw_inps: tuple[str, ...],
    attrs: dict[str, Any],
    constants: dict[str, np.ndarray],
    shapes: dict[str, tuple[int, ...]],
) -> np.ndarray | None:
    """Evaluate a pure compile-time constant ONNX node into a NumPy array, or return None."""
    if kind == 'Constant':
        if 'value' in attrs:
            return np.ascontiguousarray(numpy_helper.to_array(attrs['value']))
        if 'value_float' in attrs:
            return np.asarray(attrs['value_float'], dtype=np.float32)
        if 'value_int' in attrs:
            return np.asarray(attrs['value_int'], dtype=np.int64)
        if 'value_floats' in attrs:
            return np.asarray(attrs['value_floats'], dtype=np.float32)
        if 'value_ints' in attrs:
            return np.asarray(attrs['value_ints'], dtype=np.int64)
        return None

    if kind == 'Shape':
        src = raw_inps[0] if raw_inps else ''
        sh = shapes.get(src)
        if sh is None:
            return None
        start = int(attrs.get('start', 0))
        end = attrs.get('end')
        arr = np.asarray(sh, dtype=np.int64)
        return np.ascontiguousarray(arr[start:end])

    if kind == 'Size':
        src = raw_inps[0] if raw_inps else ''
        sh = shapes.get(src)
        if sh is None:
            return None
        return np.asarray(math.prod(sh), dtype=np.int64)

    if kind == 'ConstantOfShape':
        if not raw_inps or raw_inps[0] not in constants:
            return None
        sh = tuple(int(v) for v in constants[raw_inps[0]].reshape(-1))
        val = numpy_helper.to_array(attrs['value']).reshape(-1)[0] if 'value' in attrs else np.float32(0.0)
        return np.full(sh, val)

    # All remaining constant folds require every non-empty input to be in `constants`
    if not raw_inps or not all((not x) or (x in constants) for x in raw_inps):
        return None
    arrs = [constants[x] if x else None for x in raw_inps]

    try:
        if kind == 'Identity':
            return np.ascontiguousarray(arrs[0])
        if kind == 'Cast':
            return np.ascontiguousarray(arrs[0].astype(_onnx_dtype_to_np(int(attrs.get('to', TensorProto.FLOAT)))))
        if kind == 'Range':
            return np.arange(arrs[0].item(), arrs[1].item(), arrs[2].item(), dtype=arrs[0].dtype)
        if kind == 'Unsqueeze':
            axes = attrs.get('axes')
            if axes is None and len(arrs) >= 2 and arrs[1] is not None:
                axes = [int(v) for v in arrs[1].reshape(-1)]
            out_r = arrs[0].ndim + len(axes)
            norm_axes = sorted(a + out_r if a < 0 else a for a in axes)
            res = arrs[0]
            for a in norm_axes:
                res = np.expand_dims(res, axis=a)
            return np.ascontiguousarray(res)
        if kind == 'Squeeze':
            axes = attrs.get('axes')
            if axes is None and len(arrs) >= 2 and arrs[1] is not None:
                axes = tuple(int(v) for v in arrs[1].reshape(-1))
            if axes is None:
                return np.ascontiguousarray(np.squeeze(arrs[0]))
            return np.ascontiguousarray(np.squeeze(arrs[0], axis=tuple(axes)))
        if kind == 'Reshape':
            new_sh = [int(v) for v in arrs[1].reshape(-1)]
            if attrs.get('allowzero', 0) == 0:
                new_sh = [arrs[0].shape[i] if v == 0 else v for i, v in enumerate(new_sh)]
            return np.ascontiguousarray(arrs[0].reshape(new_sh))
        if kind == 'Transpose':
            perm = attrs.get('perm')
            return np.ascontiguousarray(np.transpose(arrs[0], perm))
        if kind == 'Concat':
            axis = int(attrs.get('axis', 0))
            return np.ascontiguousarray(np.concatenate([a for a in arrs if a is not None], axis=axis))
        if kind == 'Gather':
            axis = int(attrs.get('axis', 0))
            return np.ascontiguousarray(np.take(arrs[0], arrs[1].astype(np.int64), axis=axis))
        if kind == 'Slice':
            data = arrs[0]
            starts = [int(v) for v in (arrs[1].reshape(-1) if len(arrs) > 1 and arrs[1] is not None else attrs.get('starts', ()))]
            ends = [int(v) for v in (arrs[2].reshape(-1) if len(arrs) > 2 and arrs[2] is not None else attrs.get('ends', ()))]
            axes = [int(v) for v in (arrs[3].reshape(-1) if len(arrs) > 3 and arrs[3] is not None else attrs.get('axes', range(len(starts))))]
            steps = [int(v) for v in (arrs[4].reshape(-1) if len(arrs) > 4 and arrs[4] is not None else [1] * len(starts))]
            sl = [slice(None)] * data.ndim
            for s, e, a, st in zip(starts, ends, axes, steps, strict=True):
                a_n = a + data.ndim if a < 0 else a
                if st < 0 and abs(e) > data.shape[a_n] * 2:
                    sl[a_n] = slice(s, None, st)
                else:
                    sl[a_n] = slice(s, e, st)
            return np.ascontiguousarray(data[tuple(sl)])
        if kind == 'Expand':
            tgt = tuple(int(v) for v in arrs[1].reshape(-1))
            b_sh = np.broadcast_shapes(arrs[0].shape, tgt)
            return np.ascontiguousarray(np.broadcast_to(arrs[0], b_sh))
        if kind == 'Tile':
            reps = tuple(int(v) for v in arrs[1].reshape(-1))
            return np.ascontiguousarray(np.tile(arrs[0], reps))
        if kind == 'Add':
            return np.ascontiguousarray(arrs[0] + arrs[1])
        if kind == 'Sub':
            return np.ascontiguousarray(arrs[0] - arrs[1])
        if kind == 'Mul':
            return np.ascontiguousarray(arrs[0] * arrs[1])
        if kind == 'Div':
            if np.issubdtype(arrs[0].dtype, np.integer) and np.issubdtype(arrs[1].dtype, np.integer):
                return np.ascontiguousarray(np.trunc(arrs[0] / arrs[1]).astype(arrs[0].dtype))
            return np.ascontiguousarray(arrs[0] / arrs[1])
        if kind == 'Pow':
            return np.ascontiguousarray(np.power(arrs[0], arrs[1]))
        if kind == 'Sqrt':
            return np.ascontiguousarray(np.sqrt(arrs[0]))
        if kind == 'Exp':
            return np.ascontiguousarray(np.exp(arrs[0]))
        if kind == 'Neg':
            return np.ascontiguousarray(-arrs[0])
        if kind == 'Floor':
            return np.ascontiguousarray(np.floor(arrs[0]))
        if kind == 'Ceil':
            return np.ascontiguousarray(np.ceil(arrs[0]))
        if kind == 'Equal':
            return np.ascontiguousarray(arrs[0] == arrs[1])
        if kind == 'Less':
            return np.ascontiguousarray(arrs[0] < arrs[1])
        if kind == 'Greater':
            return np.ascontiguousarray(arrs[0] > arrs[1])
        if kind == 'Trilu':
            k = int(arrs[1].item()) if len(arrs) > 1 and arrs[1] is not None else 0
            return (np.triu if attrs.get('upper', 1) else np.tril)(arrs[0], k)
        if kind == 'Where':
            return np.ascontiguousarray(np.where(arrs[0], arrs[1], arrs[2]))
        if kind == 'ReduceProd':
            axes = attrs.get('axes')
            if axes is None and len(arrs) > 1 and arrs[1] is not None:
                axes = tuple(int(v) for v in arrs[1].reshape(-1))
            return np.ascontiguousarray(np.prod(arrs[0], axis=tuple(axes) if axes is not None else None, keepdims=bool(attrs.get('keepdims', 1))))
        if kind == 'Clip':
            lo = arrs[1] if len(arrs) > 1 else None
            hi = arrs[2] if len(arrs) > 2 else None
            return np.ascontiguousarray(np.clip(arrs[0], lo, hi))
    except Exception:
        return None
    return None


def _resolve_onnx_pool2d_geometry(
    ih: int,
    iw: int,
    attrs: dict[str, Any],
) -> tuple[tuple[int, int], tuple[int, int], tuple[int, int, int, int], tuple[int, int], int, int, bool, str]:
    """Resolve ONNX 2D pooling geometry (`auto_pad`, explicit `pads`, `dilations`, `ceil_mode`) per ONNX spec."""
    ks = tuple(int(v) for v in attrs.get('kernel_shape', (1, 1)))
    if len(ks) == 1:
        ks = (ks[0], ks[0])
    st = tuple(int(v) for v in attrs.get('strides', (1, 1)))
    if len(st) == 1:
        st = (st[0], st[0])
    dils = tuple(int(v) for v in attrs.get('dilations', (1, 1)))
    if len(dils) == 1:
        dils = (dils[0], dils[0])
    ceil_mode = bool(int(attrs.get('ceil_mode', 0)))
    ap_raw = attrs.get('auto_pad', 'NOTSET')
    auto_pad = ap_raw.decode('utf-8') if isinstance(ap_raw, (bytes, bytearray)) else str(ap_raw)
    ek_h = dils[0] * (ks[0] - 1) + 1
    ek_w = dils[1] * (ks[1] - 1) + 1

    if auto_pad == 'VALID':
        pads = (0, 0, 0, 0)
        oh = (ih - ek_h) // st[0] + 1
        ow = (iw - ek_w) // st[1] + 1
    elif auto_pad in ('SAME_UPPER', 'SAME_LOWER'):
        oh = (ih + st[0] - 1) // st[0]
        ow = (iw + st[1] - 1) // st[1]
        pad_h = max(0, (oh - 1) * st[0] + ek_h - ih)
        pad_w = max(0, (ow - 1) * st[1] + ek_w - iw)
        if auto_pad == 'SAME_UPPER':
            pt, pl = pad_h // 2, pad_w // 2
            pb, pr = pad_h - pt, pad_w - pl
        else:
            pb, pr = pad_h // 2, pad_w // 2
            pt, pl = pad_h - pb, pad_w - pr
        pads = (pt, pl, pb, pr)
    else:
        raw_p = tuple(int(v) for v in attrs.get('pads', (0, 0, 0, 0)))
        if len(raw_p) == 2:
            pads = (raw_p[0], raw_p[1], raw_p[0], raw_p[1])
        else:
            pads = (raw_p[0], raw_p[1], raw_p[2], raw_p[3])
        pt, pl, pb, pr = pads
        if ceil_mode:
            oh = math.ceil((ih + pt + pb - ek_h) / st[0]) + 1
            ow = math.ceil((iw + pl + pr - ek_w) / st[1]) + 1
            if oh > 1 and (oh - 1) * st[0] >= ih + pt:
                oh -= 1
            if ow > 1 and (ow - 1) * st[1] >= iw + pl:
                ow -= 1
        else:
            oh = (ih + pt + pb - ek_h) // st[0] + 1
            ow = (iw + pl + pr - ek_w) // st[1] + 1
    return ks, st, pads, dils, int(oh), int(ow), ceil_mode, auto_pad


def _infer_node_shape(
    kind: str,
    raw_inps: tuple[str, ...],
    attrs: dict[str, Any],
    shapes: dict[str, tuple[int, ...]],
    constants: dict[str, np.ndarray],
) -> tuple[int, ...]:
    """Deterministic fallback static shape inference when `onnx.shape_inference` omits a tensor."""
    in0 = shapes.get(raw_inps[0], ()) if raw_inps else ()
    if kind in ('Add', 'Sub', 'Mul', 'Div', 'Pow'):
        in1 = shapes.get(raw_inps[1], ()) if len(raw_inps) > 1 else ()
        if in0 and in1:
            try:
                return tuple(np.broadcast_shapes(in0, in1))
            except ValueError:
                return in0
        return in0 or in1
    if kind in ('Elu', 'Selu', 'Celu', 'LogSoftmax', 'Abs', 'Round', 'Floor', 'Ceil', 'Cos', 'Sin',
                'Sigmoid', 'Tanh', 'Neg', 'Sqrt', 'Reciprocal', 'Gelu', 'Erf', 'Silu', 'Relu',
                'Clip', 'LeakyRelu', 'HardSigmoid', 'HardSwish', 'Mish', 'Softplus', 'Exp', 'Log',
                'Softmax', 'LayerNormalization', 'RMSNormalization', 'GroupNormalization',
                'BatchNormalization', 'Identity', 'Cast', 'Dropout', 'GatherElements'):
        return in0
    if kind == 'MatMul' and len(raw_inps) >= 2:
        s0, s1 = shapes.get(raw_inps[0], ()), shapes.get(raw_inps[1], ())
        if len(s0) >= 2 and len(s1) >= 2:
            b = np.broadcast_shapes(s0[:-2], s1[:-2]) if (len(s0) > 2 or len(s1) > 2) else ()
            return (*b, s0[-2], s1[-1])
    if kind == 'Gemm' and len(raw_inps) >= 2:
        s0, s1 = shapes.get(raw_inps[0], ()), shapes.get(raw_inps[1], ())
        if len(s0) == 2 and len(s1) == 2:
            m = s0[1] if int(attrs.get('transA', 0)) else s0[0]
            n = s1[0] if int(attrs.get('transB', 0)) else s1[1]
            return (m, n)
    if kind == 'Transpose' and in0:
        perm = tuple(int(p) for p in attrs.get('perm', reversed(range(len(in0)))))
        return tuple(in0[p] for p in perm)
    if kind == 'Reshape' and in0 and len(raw_inps) >= 2 and raw_inps[1] in constants:
        req = [int(v) for v in constants[raw_inps[1]].reshape(-1)]
        if attrs.get('allowzero', 0) == 0:
            req = [in0[i] if v == 0 else v for i, v in enumerate(req)]
        tot = math.prod(in0)
        if -1 in req:
            known = math.prod(v for v in req if v != -1)
            req = [tot // known if v == -1 else v for v in req]
        return tuple(req)
    if kind == 'Tile' and in0 and raw_inps[1] in constants:
        return tuple(d * int(r) for d, r in zip(in0, constants[raw_inps[1]].flat, strict=True))
    if kind == 'Expand' and in0 and len(raw_inps) >= 2 and raw_inps[1] in constants:
        tgt = tuple(int(v) for v in constants[raw_inps[1]].reshape(-1))
        return tuple(np.broadcast_shapes(in0, tgt))
    if kind == 'Unsqueeze' and in0:
        axes = attrs.get('axes')
        if axes is None and len(raw_inps) >= 2 and raw_inps[1] in constants:
            axes = [int(v) for v in constants[raw_inps[1]].reshape(-1)]
        if axes is not None:
            r = len(in0) + len(axes)
            sh = list(in0)
            for a in sorted(a + r if a < 0 else a for a in axes):
                sh.insert(a, 1)
            return tuple(sh)
    if kind == 'Squeeze' and in0:
        axes = attrs.get('axes')
        if axes is None and len(raw_inps) >= 2 and raw_inps[1] in constants:
            axes = [int(v) for v in constants[raw_inps[1]].reshape(-1)]
        if axes is None:
            return tuple(d for d in in0 if d != 1)
        aset = {a + len(in0) if a < 0 else a for a in axes}
        return tuple(d for i, d in enumerate(in0) if i not in aset)
    if kind == 'Concat':
        ishs = [shapes.get(x, ()) for x in raw_inps if x]
        if ishs and all(ishs):
            ax = int(attrs.get('axis', 0))
            ax = ax + len(ishs[0]) if ax < 0 else ax
            out = list(ishs[0])
            out[ax] = sum(s[ax] for s in ishs)
            return tuple(out)
    if kind == 'GlobalAveragePool' and len(in0) == 4:
        return (in0[0], in0[1], 1, 1)
    if kind in ('AveragePool', 'MaxPool') and len(in0) == 4:
        _, _, _, _, oh, ow, _, _ = _resolve_onnx_pool2d_geometry(int(in0[2]), int(in0[3]), attrs)
        return (in0[0], in0[1], oh, ow)
    if kind in ('ReduceMean', 'ReduceSum') and in0:
        axes = attrs.get('axes')
        if axes is None and len(raw_inps) >= 2 and raw_inps[1] in constants:
            axes = [int(v) for v in constants[raw_inps[1]].reshape(-1)]
        aset = {a + len(in0) if a < 0 else a for a in (axes if axes is not None else range(len(in0)))}
        if bool(attrs.get('keepdims', 1)):
            return tuple(1 if i in aset else d for i, d in enumerate(in0))
        return tuple(d for i, d in enumerate(in0) if i not in aset)
    if kind == 'Resize' and len(in0) == 4:
        if len(raw_inps) >= 4 and raw_inps[3] and raw_inps[3] in constants:
            return tuple(int(v) for v in constants[raw_inps[3]].reshape(-1))
        if len(raw_inps) >= 3 and raw_inps[2] and raw_inps[2] in constants:
            sc = constants[raw_inps[2]].reshape(-1)
            return tuple(int(math.floor(d * float(s))) for d, s in zip(in0, sc, strict=True))
    if kind == 'Conv' and in0 and len(raw_inps) >= 2 and raw_inps[1] in shapes:
        wsh = shapes[raw_inps[1]]
        if len(in0) == 4 and len(wsh) == 4:
            sh_s = tuple(int(v) for v in attrs.get('strides', (1, 1)))
            pads = tuple(int(v) for v in attrs.get('pads', (0, 0, 0, 0)))
            dils = tuple(int(v) for v in attrs.get('dilations', (1, 1)))
            oh = (in0[2] + pads[0] + pads[2] - dils[0] * (wsh[2] - 1) - 1) // sh_s[0] + 1
            ow = (in0[3] + pads[1] + pads[3] - dils[1] * (wsh[3] - 1) - 1) // sh_s[1] + 1
            return (in0[0], wsh[0], oh, ow)
        if len(in0) == 3 and len(wsh) == 3:
            st = int(attrs.get('strides', (1,))[0])
            pads = tuple(int(v) for v in attrs.get('pads', (0, 0)))
            dil = int(attrs.get('dilations', (1,))[0])
            ol = (in0[2] + pads[0] + pads[1] - dil * (wsh[2] - 1) - 1) // st + 1
            return (in0[0], wsh[0], ol)
    return ()


def _norm_slice_bound(val: int, dim_len: int, step: int) -> int:
    if val < 0:
        val += dim_len
    if step > 0:
        return max(0, min(dim_len, val))
    return max(-1, min(dim_len - 1, val))


def import_onnx_to_frontend(path: Path | str, runtime_inputs: dict[str, np.ndarray] | None = None) -> FrontendGraph:
    """Parse an ONNX file (Opset 14-19) into FrontendGraph for the shared OpenNPU canonicalizer."""
    model = onnx.load(Path(path), load_external_data=False)
    if model.functions:
        raise ValueError('ONNX local functions are not supported')
    shapes, types = _tensor_metadata(model)
    graph = model.graph

    constants: dict[str, np.ndarray] = {}
    for init in graph.initializer:
        if init.data_location == TensorProto.EXTERNAL:
            raise ValueError(f'External ONNX initializer {init.name!r} is not supported')
        arr = np.ascontiguousarray(numpy_helper.to_array(init))
        constants[init.name] = arr
        shapes[init.name] = tuple(arr.shape)

    inputs: dict[str, tuple[tuple[int, ...], str]] = {}
    for inp in graph.input:
        if inp.name in constants:
            continue
        if inp.name not in shapes:
            if runtime_inputs and inp.name in runtime_inputs:
                shapes[inp.name] = tuple(runtime_inputs[inp.name].shape)
            else:
                raise ValueError(f'ONNX input {inp.name!r} lacks static shape')
        tt = inp.type.tensor_type
        dtype = 'bf16' if tt.elem_type == TensorProto.BFLOAT16 else 'fp32'
        inputs[inp.name] = (shapes[inp.name], dtype)

    # Alias map for zero-cost Identity/Cast/Dropout pass-throughs
    alias: dict[str, str] = {}

    def resolve(name: str) -> str:
        while name in alias:
            name = alias[name]
        return name

    # Pre-count consumers & track which tensors feed MatMul/Mul (to distinguish Attention K^T from NCHW->NHWC!)
    graph_out_names = {o.name for o in graph.output}
    used_onnx_names: set[str] = (
        set(inputs) | set(constants) | graph_out_names
        | {o for nd in graph.node for o in nd.output if o}
    )

    def _fresh_onnx(stem: str) -> str:
        if stem not in used_onnx_names and stem not in constants:
            used_onnx_names.add(stem)
            return stem
        idx = 0
        while f'{stem}_{idx}' in used_onnx_names or f'{stem}_{idx}' in constants:
            idx += 1
        nm = f'{stem}_{idx}'
        used_onnx_names.add(nm)
        return nm

    consumer_counts: dict[str, int] = dict.fromkeys(graph_out_names, 1)
    consumer_ops: dict[str, set[str]] = {}
    for nd in graph.node:
        for inp in nd.input:
            if inp:
                consumer_counts[inp] = consumer_counts.get(inp, 0) + 1
                consumer_ops.setdefault(inp, set()).add(nd.op_type)

    nodes: list[FrontendNode] = []
    # Track emitted slice metadata so Concat([Slice[k:N], Slice[0:k]], dim=d) folds cleanly into `roll`
    slice_meta: dict[str, tuple[str, int, int, int]] = {}
    # CSE map for identical `(src, perm)` Transpose nodes (avoids duplicate HeadLayoutOp after K-transpose decomp)
    transpose_cse: dict[tuple[str, tuple[int, ...]], str] = {}

    comparisons = {}
    for node in graph.node:
        attrs = {a.name: helper.get_attribute_value(a) for a in node.attribute}
        kind = node.op_type
        raw_inps = tuple(resolve(a) if a else '' for a in node.input)
        inps = tuple(a for a in raw_inps if a)
        outs = tuple(node.output)
        out = outs[0] if outs else ''

        # CastLike uses the second operand's type, never its runtime value.
        if kind == 'CastLike':
            dst = types.get(node.input[1])
            if dst is None:
                raise ValueError('CastLike requires a known target type')
            kind, attrs = 'Cast', dict(to=dst)
            inps = raw_inps = raw_inps[:1]

        # 1. Pure compile-time constant subgraph folding
        if len(outs) == 1:
            folded = _fold_constant_node(kind, raw_inps, attrs, constants, shapes)
            if folded is not None:
                constants[out] = folded
                shapes[out] = tuple(folded.shape)
                continue

        # 2. Elide only identities. Do not infer source semantics from the
        # internal float storage dtype or the values of a particular input.
        if kind == 'Cast':
            src = types.get(node.input[0]) if node.input else None
            dst = attrs.get('to')
            if src == dst == TensorProto.BOOL and raw_inps[0] in comparisons:
                alias[out] = raw_inps[0]
                continue
            if src != dst or src not in (TensorProto.FLOAT, TensorProto.BFLOAT16):
                raise ValueError(f'ONNX Cast {out!r} cannot be elided (source={src}, target={dst}). '
                                 'Only identical FLOAT or BFLOAT16 activation types are supported.')
        if kind == 'Dropout':
            mode = raw_inps[2] if len(raw_inps) > 2 else ''
            if mode:
                flag = constants.get(mode)
                if flag is None or flag.dtype != np.bool_ or flag.size != 1 or flag.item():
                    raise ValueError('ONNX Dropout requires constant training_mode=false')
            if attrs.get('training_mode', 0) or not attrs.get('is_test', 1):
                raise ValueError('ONNX Dropout in training mode is unsupported')
            if any(name and (consumer_counts.get(name) or any(v.name == name for v in graph.output))
                   for name in outs[1:]):
                raise ValueError('ONNX Dropout mask output is unsupported')
        if kind in ('Identity', 'Dropout', 'Cast') and inps:
            alias[out] = inps[0]
            if inps[0] in shapes and out not in shapes:
                shapes[out] = shapes[inps[0]]
            continue

        shape = shapes.get(out, ())
        if not shape and (len(outs) == 1 or (kind == 'MaxPool' and outs)):
            shape = _infer_node_shape(kind, raw_inps, attrs, shapes, constants)
            if shape:
                shapes[out] = shape

        if kind == 'MatMul':
            nodes.append(FrontendNode('matmul', inps, out, shape, 'fp32', attrs={'transB': 0}))
        elif kind == 'Gemm':
            trans_a = int(attrs.get('transA', 0))
            trans_b = int(attrs.get('transB', 0))
            alpha = float(attrs.get('alpha', 1.0))
            beta = float(attrs.get('beta', 1.0))
            if trans_a != 0:
                nodes.append(FrontendNode(f'onnx.{kind}', inps, out, shape, 'fp32', attrs=attrs))
            else:
                w_name = inps[1]
                b_name = inps[2] if len(inps) >= 3 else None
                if alpha != 1.0 and w_name in constants:
                    wn = _fresh_onnx(f'{w_name}__alpha')
                    constants[wn] = np.ascontiguousarray(constants[w_name].astype(np.float32) * alpha)
                    w_name = wn
                elif alpha != 1.0:
                    nodes.append(FrontendNode(f'onnx.{kind}', inps, out, shape, 'fp32', attrs=attrs))
                    continue
                if b_name is not None and beta != 1.0:
                    if b_name in constants:
                        bn = _fresh_onnx(f'{b_name}__beta')
                        constants[bn] = np.ascontiguousarray(constants[b_name].astype(np.float32) * beta)
                        b_name = bn
                    else:
                        nodes.append(FrontendNode(f'onnx.{kind}', inps, out, shape, 'fp32', attrs=attrs))
                        continue
                lin_inps = (inps[0], w_name, b_name) if b_name is not None else (inps[0], w_name)
                nodes.append(FrontendNode('linear', lin_inps, out, shape, 'fp32', attrs={'transB': trans_b}))
        elif kind == 'Add':
            nodes.append(FrontendNode('add', inps, out, shape, 'fp32'))
        elif kind == 'Sub':
            if len(inps) == 2 and inps[0] in constants and constants[inps[0]].size == 1 and inps[1] not in constants:
                nodes.append(FrontendNode('rsub', (inps[1],), out, shape, 'fp32',
                                          attrs={'scalar': float(constants[inps[0]].reshape(-1)[0])}))
            else:
                nodes.append(FrontendNode('sub', inps, out, shape, 'fp32'))
        elif kind == 'Mul':
            nodes.append(FrontendNode('mul', inps, out, shape, 'fp32'))
        elif kind == 'Div':
            # 1) Fold `Div(1.0, Sqrt(y))` -> `rsqrt(y)` and `Div(x, Sqrt(y))` -> `x * rsqrt(y)` (ONNX RMSNorm!)
            b_nd = next((nd for nd in reversed(nodes) if nd.output == inps[1]), None) if len(inps) == 2 else None
            if b_nd is not None and b_nd.op == 'sqrt' and len(b_nd.inputs) == 1:
                if inps[0] in constants and constants[inps[0]].size == 1 and abs(float(constants[inps[0]].reshape(-1)[0]) - 1.0) < 1e-6:
                    if consumer_counts.get(inps[1], 0) <= 1:
                        nodes.remove(b_nd)
                    nodes.append(FrontendNode('rsqrt', b_nd.inputs, out, shape, 'fp32'))
                    continue
                if consumer_counts.get(inps[1], 0) <= 1:
                    nodes.remove(b_nd)
                rsq_n = _fresh_onnx(f'{out}__rsqrt')
                shapes[rsq_n] = b_nd.shape
                nodes.append(FrontendNode('rsqrt', b_nd.inputs, rsq_n, b_nd.shape, 'fp32'))
                nodes.append(FrontendNode('mul', (inps[0], rsq_n), out, shape, 'fp32'))
                continue
            # 2) Fold division by constant scalar into exact `mul(x, 1/c)` for attention & GELU fusion parity
            if len(inps) == 2 and inps[1] in constants and constants[inps[1]].size == 1:
                cval = float(constants[inps[1]].reshape(-1)[0])
                if cval != 0.0:
                    nodes.append(FrontendNode('mul', (inps[0],), out, shape, 'fp32', attrs={'scalar': 1.0 / cval}))
                    continue
            nodes.append(FrontendNode('div', inps, out, shape, 'fp32'))
        elif kind == 'Pow':
            exp_val = None
            if len(inps) == 2 and inps[1] in constants and constants[inps[1]].size == 1:
                exp_val = float(constants[inps[1]].reshape(-1)[0])
            if exp_val is not None:
                nodes.append(FrontendNode('pow', (inps[0],), out, shape, 'fp32', attrs={'exponent': exp_val}))
            else:
                nodes.append(FrontendNode('onnx.Pow', inps, out, shape, 'fp32'))
        elif kind in ('Cos', 'Sin', 'Floor', 'Round', 'Ceil'):
            nodes.append(FrontendNode(kind.lower(), inps, out, shape or shapes[inps[0]]))
        elif kind == 'Einsum':
            nodes.append(contraction(attrs['equation'], inps, out, shape, shapes, constants))
        elif kind == 'ConvTranspose':
            if attrs.get('auto_pad', b'NOTSET') not in (b'NOTSET', 'NOTSET') or 'output_shape' in attrs:
                raise ValueError('ConvTranspose requires explicit pads')
            nodes.append(FrontendNode('conv_transpose2d', inps, out, shape, attrs=dict(
                stride=attrs.get('strides', (1, 1)), padding=attrs.get('pads', (0,) * 4),
                extra=attrs.get('output_padding', (0, 0)), groups=attrs.get('group', 1),
                dilation=attrs.get('dilations', (1, 1)))))
        elif kind in ('AveragePool', 'MaxPool') and len(shapes[inps[0]]) == 3:
            avg = kind == 'AveragePool'
            p, q = attrs.get('pads', (0, 0))
            if (attrs.get('ceil_mode') or attrs.get('auto_pad', b'NOTSET') != b'NOTSET'
                    or (avg and (p or q) and not attrs.get('count_include_pad'))
                    or any(consumer_counts.get(i) or i in graph_out_names for i in outs[1:])):
                raise ValueError('Pool1d requires fixed windows, a constant divisor and values only')
            nodes.append(FrontendNode('avgpool1d' if avg else 'maxpool1d', inps, out, shape, attrs=dict(
                input_hw=(shapes[inps[0]][2], 1), kernel=(attrs['kernel_shape'][0], 1),
                stride=(attrs.get('strides', [1])[0], 1), padding=(p, 0, q, 0),
                dilation=(attrs.get('dilations', [1])[0], 1))))
        elif kind == 'GlobalMaxPool':
            hw = shapes[inps[0]][2:]
            nodes.append(FrontendNode('maxpool2d', inps, out, shape, attrs=dict(input_hw=hw, kernel=hw)))
        elif kind in ('ReduceMean', 'ReduceSum'):
            axes = attrs.get('axes')
            if len(inps) == 2:
                if inps[1] not in constants:
                    raise ValueError(f'{kind} requires static axes')
                axes = [int(v) for v in constants[inps[1]].reshape(-1)]
            if not axes and attrs.get('noop_with_empty_axes'):
                alias[out] = inps[0]
                continue
            rank = len(shapes[inps[0]])
            dims = list(axes) if axes else list(range(rank))
            if any(not -rank <= a < rank for a in dims) or len({a % rank for a in dims}) != len(dims):
                raise ValueError(f'{kind} has invalid axes {dims}')
            nodes.append(FrontendNode('mean' if kind == 'ReduceMean' else 'sum', (inps[0],), out, shape,
                                      attrs={'dims': dims, 'keepdim': bool(attrs.get('keepdims', 1))}))
        elif kind == 'GlobalAveragePool':
            nodes.append(FrontendNode('mean', (inps[0],), out, shape, 'fp32',
                                      attrs={'dims': [2, 3], 'keepdim': True}))
        elif kind == 'AveragePool':
            in_sh = shapes.get(inps[0], ())
            count_include_pad = bool(int(attrs.get('count_include_pad', 0)))
            if len(in_sh) == 4:
                ks, st, pads, dils, oh, ow, ceil_mode, auto_pad = _resolve_onnx_pool2d_geometry(
                    int(in_sh[2]), int(in_sh[3]), attrs,
                )
                pool_shape = (int(in_sh[0]), int(in_sh[1]), oh, ow)
                if not shape:
                    shape = pool_shape
                    shapes[out] = shape
                valid_ap = auto_pad in ('NOTSET', 'VALID', 'SAME_UPPER', 'SAME_LOWER')
                if valid_ap and len(ks) == 2 and ks == (in_sh[2], in_sh[3]) and all(p == 0 for p in pads) and dils == (1, 1) and not ceil_mode:
                    nodes.append(FrontendNode('mean', (inps[0],), out, shape, 'fp32',
                                              attrs={'dims': [2, 3], 'keepdim': True}))
                elif valid_ap and len(ks) == 2 and dils == (1, 1) and (not ceil_mode) and (all(p == 0 for p in pads) or count_include_pad):
                    nodes.append(FrontendNode('avgpool2d', (inps[0],), out, shape, 'fp32', attrs={
                        'input_hw': (int(in_sh[2]), int(in_sh[3])),
                        'kernel': ks, 'stride': st, 'padding': pads,
                        'count_include_pad': count_include_pad,
                    }))
                else:
                    nodes.append(FrontendNode('onnx.AveragePool', inps, out, shape, 'fp32', attrs=attrs))
            else:
                nodes.append(FrontendNode('onnx.AveragePool', inps, out, shape, 'fp32', attrs=attrs))
        elif kind == 'MaxPool':
            in_sh = shapes.get(inps[0], ())
            # Fail-closed if 2nd output (`Indices`) is live (consumed by downstream node or graph output)!
            idx_out = outs[1] if len(outs) > 1 else ''
            indices_live = bool(idx_out) and (idx_out in graph_out_names or consumer_counts.get(idx_out, 0) > 0)
            if len(in_sh) == 4:
                ks, st, pads, dils, oh, ow, ceil_mode, auto_pad = _resolve_onnx_pool2d_geometry(
                    int(in_sh[2]), int(in_sh[3]), attrs,
                )
                pool_shape = (int(in_sh[0]), int(in_sh[1]), oh, ow)
                if not shape:
                    shape = pool_shape
                    if out:
                        shapes[out] = shape
                valid_ap = auto_pad in ('NOTSET', 'VALID', 'SAME_UPPER', 'SAME_LOWER')
                if out and valid_ap and len(ks) == 2 and not indices_live:
                    nodes.append(FrontendNode('maxpool2d', (inps[0],), out, shape, 'fp32', attrs={
                        'input_hw': (int(in_sh[2]), int(in_sh[3])),
                        'kernel': ks, 'stride': st, 'padding': pads, 'dilation': dils, 'ceil_mode': ceil_mode,
                    }))
                else:
                    if out:
                        nodes.append(FrontendNode('onnx.MaxPool', inps, out, shape, 'fp32', attrs=attrs))
                    if indices_live and idx_out and idx_out != out:
                        shapes.setdefault(idx_out, shape)
                        nodes.append(FrontendNode('onnx.MaxPool', inps, idx_out, shapes[idx_out], 'fp32', attrs=attrs))
            else:
                if out:
                    nodes.append(FrontendNode('onnx.MaxPool', inps, out, shape, 'fp32', attrs=attrs))
                if indices_live and idx_out and idx_out != out:
                    shapes.setdefault(idx_out, shape)
                    nodes.append(FrontendNode('onnx.MaxPool', inps, idx_out, shapes[idx_out], 'fp32', attrs=attrs))
        elif kind == 'Sqrt':
            nodes.append(FrontendNode('sqrt', inps, out, shape, 'fp32'))
        elif kind == 'Reciprocal':
            if nodes and nodes[-1].output == inps[0] and nodes[-1].op == 'sqrt':
                sq_node = nodes.pop()
                nodes.append(FrontendNode('rsqrt', sq_node.inputs, out, shape, 'fp32'))
            else:
                nodes.append(FrontendNode('reciprocal', inps, out, shape, 'fp32'))
        elif kind == 'Silu':
            nodes.append(FrontendNode('silu', inps, out, shape, 'fp32'))
        elif kind == 'Exp':
            nodes.append(FrontendNode('exp', inps, out, shape, 'fp32'))
        elif kind == 'Log':
            nodes.append(FrontendNode('log', inps, out, shape, 'fp32'))
        elif kind == 'Trilu':
            if len(inps) > 1 and inps[1] not in constants:
                raise Diagnostic(frontend='onnx', op=kind, reason='Trilu requires a static diagonal')
            k = int(constants[inps[1]].item()) if len(inps) > 1 else 0
            nodes.append(FrontendNode('trilu', inps[:1], out, shape, attrs=dict(upper=attrs.get('upper', 1), k=k)))
        elif kind == 'DepthToSpace':
            if attrs.get('mode', b'DCR') != b'CRD':
                raise Diagnostic(frontend='onnx', op=kind, reason='DepthToSpace requires CRD order')
            nodes.append(FrontendNode('pixel_shuffle', inps, out, shape, attrs=dict(scale=int(attrs['blocksize']))))
        elif kind == 'Pad':
            if attrs.get('mode', b'constant') != b'constant' or any(a not in constants for a in inps[1:]):
                raise Diagnostic(frontend='onnx', op=kind, reason='Pad requires static constant padding')
            rank = len(shapes[inps[0]])
            axes = constants[raw_inps[3]].tolist() if len(raw_inps) > 3 and raw_inps[3] else range(rank)
            pads = [(0, 0)] * rank
            for axis, pair in zip(axes, constants[inps[1]].reshape(2, -1).T, strict=True):
                pads[axis] = tuple(map(int, pair))
            value = float(constants[raw_inps[2]].item()) if len(raw_inps) > 2 and raw_inps[2] else 0.
            shape = tuple(d + sum(p) for d, p in zip(shapes[inps[0]], pads))
            shapes[out] = shape
            nodes.append(FrontendNode('pad', inps[:1], out, shape, attrs=dict(pads=pads, value=value)))
        elif kind in ('ArgMax', 'ArgMin'):
            if attrs.get('select_last_index', 0):
                raise Diagnostic(frontend='onnx', op=kind, reason='Only first-index ties are supported')
            nodes.append(FrontendNode(kind.lower(), inps, out, shape, 'u32',
                                      dict(dim=int(attrs.get('axis', 0)), keepdim=bool(attrs.get('keepdims', 1)))))
        elif kind == 'LogSoftmax':
            nodes.append(FrontendNode('log_softmax', inps, out, shape, attrs={'dim': int(attrs.get('axis', -1))}))
        elif kind in ('Elu', 'Celu', 'Selu', 'PRelu'):
            nodes.append(FrontendNode(kind.lower(), inps, out, shape, attrs=attrs))
        elif kind in ('Greater', 'Less', 'Or'):
            comparisons[out] = (kind, inps)
            nodes.append(FrontendNode(kind, inps, out, shape))
        elif kind == 'Where':
            cond, x, y = inps
            # Recognize the strict two-sided threshold emitted for Hardshrink.
            op, operands = comparisons.get(cond, (None, ()))
            if op == 'Or' and y in constants and constants[y].size == 1 and constants[y].item() == 0:
                bounds = {}
                for name in operands:
                    if name in comparisons:
                        comparison, (a, b) = comparisons[name]
                        if a == x and b in constants and constants[b].size == 1:
                            bounds[comparison] = float(constants[b].item())
                if 'Greater' in bounds and bounds.get('Less') == -bounds['Greater']:
                    nodes.append(FrontendNode('hardshrink', (x,), out, shape, attrs={'alpha': bounds['Greater']}))
                    continue
            if cond not in constants:
                raise Diagnostic(frontend='onnx', op=kind, reason='Where requires a static boolean mask')
            nodes.append(FrontendNode('where', inps, out, shape))
        elif kind == 'Softplus':
            nodes.append(FrontendNode('softplus', inps, out, shape, 'fp32'))
        elif kind == 'Sigmoid':
            nodes.append(FrontendNode('sigmoid', inps, out, shape, 'fp32'))
        elif kind == 'Tanh':
            nodes.append(FrontendNode('tanh', inps, out, shape, 'fp32'))
        elif kind == 'Relu':
            nodes.append(FrontendNode('relu', inps, out, shape, 'fp32'))
        elif kind == 'Clip':
            lo_v = float(attrs['min']) if 'min' in attrs else None
            hi_v = float(attrs['max']) if 'max' in attrs else None
            clip_dynamic = False
            if len(raw_inps) >= 2 and raw_inps[1]:
                if raw_inps[1] in constants and constants[raw_inps[1]].size == 1:
                    lo_v = float(constants[raw_inps[1]].reshape(-1)[0])
                else:
                    clip_dynamic = True
            if len(raw_inps) >= 3 and raw_inps[2]:
                if raw_inps[2] in constants and constants[raw_inps[2]].size == 1:
                    hi_v = float(constants[raw_inps[2]].reshape(-1)[0])
                else:
                    clip_dynamic = True
            if clip_dynamic:
                # Fail-closed on runtime/non-scalar Clip bounds instead of silently dropping them (P1-06)
                nodes.append(FrontendNode('onnx.Clip', inps, out, shape, 'fp32', attrs=attrs))
            else:
                nodes.append(FrontendNode('clamp', (raw_inps[0],), out, shape, 'fp32',
                                          attrs={'min': lo_v, 'max': hi_v}))
        elif kind == 'LeakyRelu':
            alpha_v = float(attrs.get('alpha', 0.01))
            nodes.append(FrontendNode('leaky_relu', (raw_inps[0],), out, shape, 'fp32',
                                      attrs={'negative_slope': alpha_v}))
        elif kind == 'HardSigmoid':
            nodes.append(FrontendNode('hardsigmoid', (raw_inps[0],), out, shape, 'fp32',
                                      attrs={'alpha': float(attrs.get('alpha', 0.2)),
                                             'beta': float(attrs.get('beta', 0.5))}))
        elif kind == 'HardSwish':
            nodes.append(FrontendNode('hardswish', (raw_inps[0],), out, shape, 'fp32'))
        elif kind == 'Mish':
            nodes.append(FrontendNode('mish', (raw_inps[0],), out, shape, 'fp32'))
        elif kind == 'Neg':
            nodes.append(FrontendNode('mul', inps, out, shape, 'fp32', attrs={'scalar': -1.0}))
        elif kind == 'Concat':
            axis = int(attrs.get('axis', 0))
            # Algebraic identity: `Concat([Slice(x, k:N), Slice(x, 0:k)], dim=d) == roll(x, shifts=N-k, dims=d)`!
            if len(inps) == 2 and inps[0] in slice_meta and inps[1] in slice_meta:
                s0_src, s0_dim, s0_st, s0_en = slice_meta[inps[0]]
                s1_src, s1_dim, s1_st, s1_en = slice_meta[inps[1]]
                src_sh = shapes.get(s0_src, ())
                ax_n = axis + len(src_sh) if (src_sh and axis < 0) else axis
                if (s0_src == s1_src and s0_dim == s1_dim == ax_n and src_sh
                        and s1_st == 0 and s1_en == s0_st and s0_en == src_sh[ax_n]):
                    shift_amt = src_sh[ax_n] - s0_st
                    nodes.append(FrontendNode('roll', (s0_src,), out, shape, 'fp32',
                                              attrs={'shifts': (shift_amt,), 'dims': (ax_n,)}))
                    continue
            nodes.append(FrontendNode('cat', inps, out, shape, 'fp32', attrs={'dim': axis}))
        elif kind == 'Gelu':
            approx = attrs.get('approximate', b'none')
            if isinstance(approx, bytes):
                approx = approx.decode('ascii', errors='replace')
            op_name = 'gelu_tanh' if approx == 'tanh' else 'gelu_erf'
            nodes.append(FrontendNode(op_name, inps, out, shape, 'fp32'))
        elif kind == 'LayerNormalization':
            eps = float(attrs.get('epsilon', 1e-5))
            nodes.append(FrontendNode('layernorm', inps, out, shape, 'fp32', attrs={'epsilon': eps}))
        elif kind == 'RMSNormalization':
            eps = float(attrs.get('epsilon', 1e-6))
            nodes.append(FrontendNode('rmsnorm', inps, out, shape, 'fp32', attrs={'epsilon': eps}))
        elif kind == 'Softmax':
            axis = int(attrs.get('axis', -1))
            nodes.append(FrontendNode('softmax', inps, out, shape, 'fp32', attrs={'dim': axis}))
        elif kind == 'Reshape':
            nodes.append(FrontendNode('view', (inps[0],), out, shape, 'fp32'))
        elif kind == 'Transpose':
            in_sh = shapes.get(inps[0], ())
            perm = tuple(int(p) for p in attrs.get('perm', reversed(range(len(in_sh)))))
            c_ops = consumer_ops.get(out, set())
            # Decompose ONNX-folded K-transpose into canonical head-layout + last-2 transpose ONLY when
            # feeding MatMul/Mul/Expand/Concat (never NCHW->NHWC image output followed by Reshape!).
            if len(in_sh) == 4 and perm == (0, 2, 3, 1) and (c_ops & {'MatMul', 'Mul', 'Expand', 'Unsqueeze', 'Concat'}):
                mid_perm = (0, 2, 1, 3)
                mid_n = transpose_cse.get((inps[0], mid_perm))
                if mid_n is None:
                    mid_n = _fresh_onnx(f'{out}__tr_head')
                    mid_sh = (in_sh[0], in_sh[2], in_sh[1], in_sh[3])
                    shapes[mid_n] = mid_sh
                    nodes.append(FrontendNode('transpose', inps, mid_n, mid_sh, 'fp32', attrs={'perm': mid_perm}))
                    transpose_cse[(inps[0], mid_perm)] = mid_n
                nodes.append(FrontendNode('transpose', (mid_n,), out, shape or (in_sh[0], in_sh[2], in_sh[3], in_sh[1]),
                                          'fp32', attrs={'perm': (0, 1, 3, 2)}))
                transpose_cse[(mid_n, (0, 1, 3, 2))] = out
            elif len(in_sh) == 3 and perm == (1, 2, 0) and (c_ops & {'MatMul', 'Mul', 'Expand', 'Unsqueeze', 'Concat'}):
                mid_perm = (1, 0, 2)
                mid_n = transpose_cse.get((inps[0], mid_perm))
                if mid_n is None:
                    mid_n = _fresh_onnx(f'{out}__tr_head3')
                    mid_sh = (in_sh[1], in_sh[0], in_sh[2])
                    shapes[mid_n] = mid_sh
                    nodes.append(FrontendNode('transpose', inps, mid_n, mid_sh, 'fp32', attrs={'perm': mid_perm}))
                    transpose_cse[(inps[0], mid_perm)] = mid_n
                nodes.append(FrontendNode('transpose', (mid_n,), out, shape or (in_sh[1], in_sh[2], in_sh[0]),
                                          'fp32', attrs={'perm': (0, 2, 1)}))
                transpose_cse[(mid_n, (0, 2, 1))] = out
            else:
                existing = transpose_cse.get((inps[0], perm))
                if existing is not None:
                    alias[out] = existing
                else:
                    nodes.append(FrontendNode('transpose', inps, out, shape, 'fp32', attrs={'perm': perm}))
                    transpose_cse[(inps[0], perm)] = out
        elif kind == 'Abs':
            nodes.append(FrontendNode('abs', inps, out, shape, 'fp32'))
        elif kind == 'Tile':
            # Exporters insert a singleton repetition axis before merging KV heads.
            source = shapes.get(inps[0], ())
            repeats = tuple(constants[inps[1]].reshape(-1)) if inps[1] in constants else ()
            if (not source or len(source) != len(repeats) or repeats[-1] != 1
                    or any(r < 1 or (r > 1 and d != 1) for d, r in zip(source, repeats))):
                raise ValueError('Tile requires static expansion of leading singleton axes')
            nodes.append(FrontendNode('expand', (inps[0],), out, shape, 'fp32'))
        elif kind == 'Expand':
            nodes.append(FrontendNode('expand', (inps[0],), out, shape, 'fp32'))
        elif kind == 'Flatten':
            nodes.append(FrontendNode('flatten', inps, out, shape, 'fp32'))
        elif kind == 'Squeeze':
            nodes.append(FrontendNode('squeeze', (inps[0],), out, shape, 'fp32'))
        elif kind == 'Unsqueeze':
            axes = attrs.get('axes')
            if axes is None and len(raw_inps) >= 2 and raw_inps[1] in constants:
                axes = [int(v) for v in constants[raw_inps[1]].reshape(-1)]
            dim = int(axes[0]) if axes else 0
            nodes.append(FrontendNode('unsqueeze', (inps[0],), out, shape, 'fp32', attrs={'dim': dim}))
        elif kind == 'Slice':
            in_sh = shapes.get(raw_inps[0], ())
            starts = [int(v) for v in (constants[raw_inps[1]].reshape(-1) if len(raw_inps) > 1 and raw_inps[1] in constants else attrs.get('starts', ()))]
            ends = [int(v) for v in (constants[raw_inps[2]].reshape(-1) if len(raw_inps) > 2 and raw_inps[2] in constants else attrs.get('ends', ()))]
            axes = [int(v) for v in (constants[raw_inps[3]].reshape(-1) if len(raw_inps) > 3 and raw_inps[3] in constants else attrs.get('axes', range(len(starts))))]
            steps = [int(v) for v in (constants[raw_inps[4]].reshape(-1) if len(raw_inps) > 4 and raw_inps[4] in constants else [1] * len(starts))]
            if in_sh and len(starts) == len(ends) == len(axes) == len(steps) and len(starts) >= 1:
                rank = len(in_sh)
                norm_axes = [a + rank if a < 0 else a for a in axes]
                # Detect full-axis reversal `step == -1` (how `torch.onnx.export` exports `torch.flip`)!
                if all(st == -1 for st in steps) and all(
                    (s >= in_sh[a] - 1 or s == -1) and (abs(e) > in_sh[a] * 2 or e < -in_sh[a])
                    for s, e, a in zip(starts, ends, norm_axes, strict=True)
                ):
                    out_sh = shape or in_sh
                    shapes[out] = out_sh
                    nodes.append(FrontendNode('flip', (raw_inps[0],), out, out_sh, 'fp32', attrs={'dims': tuple(norm_axes)}))
                else:
                    cur_src = raw_inps[0]
                    cur_sh = list(in_sh)
                    for si, (s_raw, e_raw, a_n, st) in enumerate(zip(starts, ends, norm_axes, steps, strict=True)):
                        s_c = _norm_slice_bound(s_raw, cur_sh[a_n], st)
                        e_c = _norm_slice_bound(e_raw, cur_sh[a_n], st)
                        new_len = max(0, (e_c - s_c + st - 1) // st) if st > 0 else max(0, (s_c - e_c - st - 1) // (-st))
                        cur_sh[a_n] = new_len
                        step_out = out if si == len(starts) - 1 else _fresh_onnx(f'{out}__sl{si}')
                        step_shape = tuple(cur_sh)
                        shapes[step_out] = step_shape
                        nodes.append(FrontendNode(
                            'slice', (cur_src,), step_out, step_shape, 'fp32',
                            attrs={'dim': a_n, 'start': s_c, 'end': e_c, 'step': st},
                        ))
                        if st == 1:
                            slice_meta[step_out] = (cur_src, a_n, s_c, e_c)
                        cur_src = step_out
            else:
                nodes.append(FrontendNode('onnx.Slice', inps, out, shape, 'fp32', attrs=attrs))
        elif kind == 'Split':
            in_sh = shapes.get(raw_inps[0], ())
            axis = int(attrs.get('axis', 0))
            if in_sh:
                rank = len(in_sh)
                ax_n = axis + rank if axis < 0 else axis
                splits = attrs.get('split')
                if len(raw_inps) >= 2 and raw_inps[1]:
                    if raw_inps[1] not in constants:
                        raise ValueError('Split requires static lengths')
                    splits = [int(v) for v in constants[raw_inps[1]].reshape(-1)]
                size, count = in_sh[ax_n], len(outs)
                if 'num_outputs' in attrs:
                    if splits is not None or attrs['num_outputs'] != count:
                        raise ValueError('Split num_outputs conflicts with split lengths or output count')
                    # Opset 18 rounds each full piece up. Only the last piece is short.
                    chunk = (size + count - 1) // count
                    splits = [chunk] * (count - 1) + [size - chunk * (count - 1)]
                if splits is None:
                    splits = [size // count] * count
                if len(splits) != count or min(splits) <= 0 or sum(splits) != size:
                    raise ValueError('Invalid static Split extents')
                off = 0
                for o_name, sz in zip(outs, splits, strict=True):
                    sz_i = int(sz)
                    o_sh = tuple(sz_i if di == ax_n else d for di, d in enumerate(in_sh))
                    shapes[o_name] = o_sh
                    nodes.append(FrontendNode(
                        'slice', (raw_inps[0],), o_name, o_sh, 'fp32',
                        attrs={'dim': ax_n, 'start': off, 'end': off + sz_i, 'step': 1},
                    ))
                    slice_meta[o_name] = (raw_inps[0], ax_n, off, off + sz_i)
                    off += sz_i
            else:
                nodes.append(FrontendNode('onnx.Split', inps, out, shape, 'fp32', attrs=attrs))
        elif kind == 'TopK' and len(outs) == 2:
            in_sh = shapes.get(raw_inps[0], ())
            axis = int(attrs.get('axis', -1))
            largest = bool(attrs.get('largest', 1))
            sorted_flag = bool(attrs.get('sorted', 1))
            k_val = int(constants[raw_inps[1]].reshape(-1)[0]) if (len(raw_inps) >= 2 and raw_inps[1] in constants) else int(attrs.get('k', 0))
            if in_sh and k_val > 0:
                ax_n = axis + len(in_sh) if axis < 0 else axis
                k_sh = tuple(k_val if di == ax_n else d for di, d in enumerate(in_sh))
                shapes[outs[0]] = k_sh
                shapes[outs[1]] = k_sh
                pair_name = _fresh_onnx(f'{outs[0]}__topk_pair')
                nodes.append(FrontendNode(
                    'topk', (raw_inps[0],), pair_name, k_sh, 'fp32',
                    attrs={'k': k_val, 'dim': axis, 'largest': largest, 'sorted': sorted_flag},
                ))
                nodes.append(FrontendNode('getitem', (pair_name,), outs[0], k_sh, 'fp32', attrs={'index': 0}))
                nodes.append(FrontendNode('getitem', (pair_name,), outs[1], k_sh, 'fp32', attrs={'index': 1}))
            else:
                nodes.append(FrontendNode('onnx.TopK', inps, out, shape, 'fp32', attrs=attrs))
        elif kind == 'GatherElements':
            axis = int(attrs.get('axis', 0))
            nodes.append(FrontendNode('gather', inps, out, shape, 'fp32', attrs={'dim': axis}))
        elif kind == 'Gather':
            axis = int(attrs.get('axis', 0))
            in_sh = shapes.get(raw_inps[0], ())
            idx_arr = constants.get(raw_inps[1]) if len(raw_inps) >= 2 else None
            if idx_arr is None and inps[0] in constants:
                raise Diagnostic(frontend='onnx', op=kind, reason='Gather requires static token IDs')
            if in_sh and idx_arr is not None:
                ax_n = axis + len(in_sh) if axis < 0 else axis
                if idx_arr.ndim == 0:
                    iv = int(idx_arr.item())
                    if iv < 0:
                        iv += in_sh[ax_n]
                    if in_sh[ax_n] == 1 and iv == 0:
                        o_sh = tuple(d for di, d in enumerate(in_sh) if di != ax_n)
                        shapes[out] = o_sh
                        nodes.append(FrontendNode('squeeze', (raw_inps[0],), out, o_sh, 'fp32'))
                    else:
                        sl_out = _fresh_onnx(f'{out}__gsl')
                        sl_sh = tuple(1 if di == ax_n else d for di, d in enumerate(in_sh))
                        o_sh = tuple(d for di, d in enumerate(in_sh) if di != ax_n)
                        shapes[sl_out] = sl_sh
                        shapes[out] = o_sh
                        nodes.append(FrontendNode('slice', (raw_inps[0],), sl_out, sl_sh, 'fp32',
                                                  attrs={'dim': ax_n, 'start': iv, 'end': iv + 1, 'step': 1}))
                        nodes.append(FrontendNode('squeeze', (sl_out,), out, o_sh, 'fp32'))
                elif idx_arr.ndim == 1:
                    vals = [int(v) + in_sh[ax_n] if int(v) < 0 else int(v) for v in idx_arr.tolist()]
                    o_sh = tuple(len(vals) if di == ax_n else d for di, d in enumerate(in_sh))
                    shapes[out] = o_sh
                    # Contiguous ascending slice
                    if vals and vals == list(range(vals[0], vals[0] + len(vals))):
                        nodes.append(FrontendNode('slice', (raw_inps[0],), out, o_sh, 'fp32',
                                                  attrs={'dim': ax_n, 'start': vals[0], 'end': vals[-1] + 1, 'step': 1}))
                    # Full reversal (`torch.flip`)
                    elif vals == list(range(in_sh[ax_n] - 1, -1, -1)):
                        nodes.append(FrontendNode('flip', (raw_inps[0],), out, o_sh, 'fp32', attrs={'dims': (ax_n,)}))
                    # Cyclic shift (`torch.roll`)
                    elif len(vals) == in_sh[ax_n] and all(vals[k] == (vals[0] + k) % in_sh[ax_n] for k in range(len(vals))):
                        nodes.append(FrontendNode('roll', (raw_inps[0],), out, o_sh, 'fp32',
                                                  attrs={'shifts': ((in_sh[ax_n] - vals[0]) % in_sh[ax_n],), 'dims': (ax_n,)}))
                    elif ax_n == 0 or (ax_n == 1 and in_sh[0] == 1):
                        nodes.append(FrontendNode('row_permute', (raw_inps[0],), out, o_sh, 'fp32', attrs={'perm': tuple(vals)}))
                    else:
                        nodes.append(FrontendNode('onnx.Gather', inps, out, o_sh, 'fp32', attrs=attrs))
                else:
                    nodes.append(FrontendNode('onnx.Gather', inps, out, shape, 'fp32', attrs=attrs))
            else:
                nodes.append(FrontendNode('onnx.Gather', inps, out, shape, 'fp32', attrs=attrs))
        elif kind == 'Resize':
            mode = attrs.get('mode', b'nearest')
            if isinstance(mode, bytes):
                mode = mode.decode('ascii', errors='replace')
            in_sh = shapes.get(raw_inps[0], ())
            if mode == 'linear' and len(in_sh) == 4 and shape[:2] == in_sh[:2]:
                coord = attrs.get('coordinate_transformation_mode', b'half_pixel')
                if (coord not in (b'half_pixel', b'align_corners', b'pytorch_half_pixel')
                        or attrs.get('antialias') or attrs.get('exclude_outside')
                        or tuple(attrs.get('axes', (2, 3))) not in ((2, 3), (0, 1, 2, 3))):
                    raise ValueError('Unsupported bilinear Resize coordinate policy')
                scales = constants[raw_inps[2]].reshape(-1) if len(raw_inps) > 2 and raw_inps[2] else ()
                if len(scales) == 4 and tuple(scales[:2]) != (1, 1):
                    raise ValueError('Resize may only scale spatial axes')
                nodes.append(FrontendNode('bilinear', (inps[0],), out, shape, attrs=dict(
                    align_corners=coord == b'align_corners', scales=tuple(scales[-2:]),
                    singleton_origin=coord == b'pytorch_half_pixel')))
                continue
            if mode == 'nearest' and len(in_sh) == 4 and len(shape) == 4:
                sh_f = shape[2] // in_sh[2] if in_sh[2] > 0 else 0
                sw_f = shape[3] // in_sh[3] if in_sh[3] > 0 else 0
                if sh_f >= 1 and sw_f >= 1 and in_sh[2] * sh_f == shape[2] and in_sh[3] * sw_f == shape[3]:
                    nodes.append(FrontendNode(
                        'nearest_nchw', (raw_inps[0],), out, shape, 'fp32',
                        attrs={'input_hw': (in_sh[2], in_sh[3]), 'scale_hw': (sh_f, sw_f)},
                    ))
                    continue
            nodes.append(FrontendNode('onnx.Resize', inps, out, shape, 'fp32', attrs=attrs))
        elif kind == 'Conv':
            strides = tuple(int(v) for v in attrs.get('strides', (1, 1)))
            dilations = tuple(int(v) for v in attrs.get('dilations', (1, 1)))
            group = int(attrs.get('group', 1))
            in_shape = shapes.get(inps[0], ())
            w_shape = shapes.get(inps[1], ()) if len(inps) >= 2 else ()
            auto_pad = attrs.get('auto_pad', b'NOTSET')
            if isinstance(auto_pad, bytes):
                auto_pad = auto_pad.decode('ascii', errors='replace')
            if len(in_shape) == 4:
                ih, iw = int(in_shape[2]), int(in_shape[3])
                if auto_pad in ('SAME_UPPER', 'SAME_LOWER') and len(w_shape) == 4:
                    kh, kw = int(w_shape[2]), int(w_shape[3])
                    oh = (ih + strides[0] - 1) // strides[0]
                    ow = (iw + strides[1] - 1) // strides[1]
                    ph = max(0, (oh - 1) * strides[0] + (kh - 1) * dilations[0] + 1 - ih)
                    pw = max(0, (ow - 1) * strides[1] + (kw - 1) * dilations[1] + 1 - iw)
                    pt, pl = (ph // 2, pw // 2) if auto_pad == 'SAME_UPPER' else ((ph + 1) // 2, (pw + 1) // 2)
                    pads = (pt, pl, ph - pt, pw - pl)
                else:
                    pads = tuple(int(v) for v in attrs.get('pads', (0, 0, 0, 0)))
                nodes.append(FrontendNode('conv2d', inps, out, shape, 'fp32', attrs={
                    'input_hw': (ih, iw), 'stride': strides, 'padding': pads,
                    'dilation': dilations, 'groups': group,
                }))
            elif len(in_shape) == 3:
                pads = tuple(int(v) for v in attrs.get('pads', (0, 0)))
                if auto_pad not in ('NOTSET', 'VALID') or len(pads) != 2 or pads[0] != pads[1]:
                    raise ValueError('Conv1d requires symmetric explicit padding')
                nodes.append(FrontendNode('conv1d', inps, out, shape, 'fp32', attrs={
                    'input_len': int(in_shape[2]),
                    'stride': int(strides[0]),
                    'padding': int(pads[0]),
                    'dilation': int(dilations[0]),
                    'groups': group,
                }))
            else:
                nodes.append(FrontendNode('onnx.Conv', inps, out, shape, 'fp32', attrs=attrs))
        elif kind == 'BatchNormalization' and len(raw_inps) >= 5 and all(raw_inps[i] in constants for i in range(1, 5)):
            eps = float(attrs.get('epsilon', 1e-5))
            gamma = constants[raw_inps[1]].astype(np.float32).reshape(-1)
            beta = constants[raw_inps[2]].astype(np.float32).reshape(-1)
            mean = constants[raw_inps[3]].astype(np.float32).reshape(-1)
            var = constants[raw_inps[4]].astype(np.float32).reshape(-1)
            factor = gamma / np.sqrt(var + eps)
            # Fold directly into preceding single-user Conv (`conv2d` or `conv1d`)!
            if (nodes and nodes[-1].output == raw_inps[0]
                    and nodes[-1].op in ('conv2d', 'conv1d')
                    and consumer_counts.get(raw_inps[0], 0) == 1
                    and nodes[-1].inputs[1] in constants):
                conv_nd = nodes.pop()
                w_arr = constants[conv_nd.inputs[1]].astype(np.float32)
                b_arr = (
                    constants[conv_nd.inputs[2]].astype(np.float32).reshape(-1)
                    if len(conv_nd.inputs) >= 3 and conv_nd.inputs[2] in constants
                    else np.zeros(w_arr.shape[0], dtype=np.float32)
                )
                w_shape_bcast = (-1, 1, 1, 1) if w_arr.ndim == 4 else (-1, 1, 1)
                w_folded = np.ascontiguousarray(w_arr * factor.reshape(w_shape_bcast))
                b_folded = np.ascontiguousarray((b_arr - mean) * factor + beta)
                wn = _fresh_onnx(f'{out}__bn_w')
                bn = _fresh_onnx(f'{out}__bn_b')
                constants[wn] = w_folded
                constants[bn] = b_folded
                nodes.append(FrontendNode(conv_nd.op, (conv_nd.inputs[0], wn, bn), out, shape, 'fp32', attrs=conv_nd.attrs))
            else:
                # Standalone BatchNorm -> affine `x * factor + (beta - mean * factor)`
                in_sh = shapes.get(raw_inps[0], shape)
                b_sh = (1, -1, 1, 1) if len(in_sh) == 4 else ((1, -1, 1) if len(in_sh) == 3 else (1, -1))
                sc_n = _fresh_onnx(f'{out}__bn_sc')
                sh_n = _fresh_onnx(f'{out}__bn_sh')
                mid_n = _fresh_onnx(f'{out}__bn_mul')
                constants[sc_n] = np.ascontiguousarray(factor.reshape(b_sh))
                constants[sh_n] = np.ascontiguousarray((beta - mean * factor).reshape(b_sh))
                shapes[mid_n] = shape
                nodes.append(FrontendNode('mul', (raw_inps[0], sc_n), mid_n, shape, 'fp32'))
                nodes.append(FrontendNode('add', (mid_n, sh_n), out, shape, 'fp32'))
        elif kind == 'InstanceNormalization':
            eps = float(attrs.get('epsilon', 1e-5))
            in_sh = shapes.get(raw_inps[0], ())
            out_sh = shape or in_sh
            if out_sh:
                shapes[out] = out_sh
            if len(in_sh) == 4 and in_sh[0] == 1:
                nodes.append(FrontendNode('groupnorm', inps, out, out_sh, attrs=dict(groups=in_sh[1], epsilon=eps)))
            else:
                nodes.append(FrontendNode('onnx.InstanceNormalization', inps, out, out_sh, attrs={'epsilon': eps}))
        elif kind == 'GroupNormalization':
            eps = float(attrs.get('epsilon', 1e-5))
            num_groups = int(attrs.get('num_groups', 1))
            # Opset 18 stores one scale and bias per group. Newer versions
            # can supply one per channel. Expand only static group parameters.
            channels = shape[1]
            if num_groups < 1 or channels % num_groups:
                raise ValueError('GroupNormalization requires equal channel groups')
            affine = []
            for name in inps[1:]:
                if name not in constants or constants[name].shape not in ((channels,), (num_groups,)):
                    raise ValueError('GroupNormalization requires constant vector scale and bias')
                if constants[name].size == num_groups and num_groups != channels:
                    expanded = _fresh_onnx(f'{out}_affine')
                    constants[expanded] = constants[name].repeat(channels // num_groups)
                    name = expanded
                affine.append(name)
            nodes.append(FrontendNode('groupnorm', (inps[0], *affine), out, shape, 'fp32',
                                      attrs={'groups': num_groups, 'epsilon': eps}))
        elif kind == 'Erf':
            nodes.append(FrontendNode('erf', inps, out, shape, 'fp32'))
        else:
            nodes.append(FrontendNode(f'onnx.{kind}', inps, out, shape, 'fp32', attrs=attrs))

    outputs = tuple(resolve(v.name) for v in graph.output)
    if not outputs:
        raise ValueError('Expected at least one ONNX output')
    # Post-pass: fuse standard ONNX GroupNorm decomposition
    #   Reshape([1,G,...]) -> InstanceNormalization(ones, zeros, eps) -> Reshape([1,C,H,W]) -> Mul(gamma) -> Add(beta)
    by_out = {n.output: n for n in nodes}
    users: dict[str, int] = dict.fromkeys(outputs, 1)
    for n in nodes:
        for inp in n.inputs:
            users[inp] = users.get(inp, 0) + 1
    gn_repl: dict[str, FrontendNode] = {}
    gn_dead: set[str] = set()
    for n in nodes:
        if n.op != 'add' or len(n.inputs) != 2:
            continue
        mul_name, beta_name = (n.inputs[0], n.inputs[1]) if n.inputs[1] in constants else (
            (n.inputs[1], n.inputs[0]) if n.inputs[0] in constants else (None, None)
        )
        mul_nd = by_out.get(mul_name) if mul_name else None
        if mul_nd is None or mul_nd.op != 'mul' or len(mul_nd.inputs) != 2:
            continue
        r2_name, gamma_name = (mul_nd.inputs[0], mul_nd.inputs[1]) if mul_nd.inputs[1] in constants else (
            (mul_nd.inputs[1], mul_nd.inputs[0]) if mul_nd.inputs[0] in constants else (None, None)
        )
        r2_nd = by_out.get(r2_name) if r2_name else None
        if r2_nd is None or r2_nd.op != 'view' or len(r2_nd.inputs) != 1:
            continue
        in_nd = by_out.get(r2_nd.inputs[0])
        if in_nd is None or in_nd.op != 'onnx.InstanceNormalization' or len(in_nd.inputs) < 3:
            continue
        r1_nd = by_out.get(in_nd.inputs[0])
        if r1_nd is None or r1_nd.op != 'view' or len(r1_nd.inputs) != 1:
            continue
        x_src = r1_nd.inputs[0]
        x_sh = shapes.get(x_src, ())
        if len(x_sh) != 4 or x_sh[0] != 1 or len(r1_nd.shape) < 2:
            continue
        s_arr = constants.get(in_nd.inputs[1])
        b_arr = constants.get(in_nd.inputs[2])
        if s_arr is None or b_arr is None or not (np.allclose(s_arr, 1.0, atol=1e-5) and np.allclose(b_arr, 0.0, atol=1e-5)):
            continue
        num_groups = int(r1_nd.shape[1])
        c_dim = int(x_sh[1])
        if num_groups <= 0 or c_dim % num_groups != 0:
            continue
        g1d = _fresh_onnx(f'{n.output}__gn_g')
        b1d = _fresh_onnx(f'{n.output}__gn_b')
        for dest, src in ((g1d, gamma_name), (b1d, beta_name)):
            values = np.broadcast_to(constants[src].reshape(-1), (c_dim,))
            constants[dest] = np.ascontiguousarray(values, dtype=np.float32)
        gn_repl[n.output] = FrontendNode(
            'groupnorm', (x_src, g1d, b1d), n.output, x_sh, 'fp32',
            attrs={'groups': num_groups, 'epsilon': float(in_nd.attrs.get('epsilon', 1e-5))},
        )
        shapes[n.output] = x_sh
        for tmp in (mul_nd.output, r2_nd.output, in_nd.output, r1_nd.output):
            if users.get(tmp, 0) <= 1:
                gn_dead.add(tmp)
    if gn_repl:
        nodes = [gn_repl.get(n.output, n) for n in nodes if n.output not in gn_dead]

    return FrontendGraph(inputs, constants, nodes, outputs[0], source_frontend='onnx',
                         extra_outputs=outputs[1:])
