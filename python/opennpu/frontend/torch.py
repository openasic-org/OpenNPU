"""PyTorch `torch.export` frontend lowering into the shared OpenNPU FrontendGraph.

Produces a FrontendGraph consumed by `base_frontend_canonical.canonicalize_to_graph_ir`.
Never executes operators on the host CPU as a fallback; unknown ATen targets become
explicit FrontendNode ops that `canonicalize_to_graph_ir` surfaces as GapDiagnostics.
"""

from __future__ import annotations

from typing import Any
import numpy as np

from opennpu.frontend.canonical import FrontendGraph, FrontendNode


def _tensor_shape(node) -> tuple[int, ...]:
    val = node.meta.get('val')
    if val is None or not hasattr(val, 'shape'):
        raise ValueError(f'Exported FX node {node.name!r} lacks static tensor shape metadata')
    shape = []
    for d in val.shape:
        if not isinstance(d, int):
            raise ValueError(f'Dynamic symbolic dimension {d!r} on node {node.name!r} is unsupported')
        shape.append(int(d))
    return tuple(shape)


def _tensor_dtype(node) -> str:
    val = node.meta.get('val')
    if val is None or not hasattr(val, 'dtype'):
        return 'fp32'
    s = str(val.dtype)
    if 'bfloat16' in s:
        return 'bf16'
    return 'fp32'


def _arg_name(arg, scalar_collector) -> tuple[str | None, float | None]:
    import torch.fx as fx
    if isinstance(arg, fx.Node):
        return arg.name, None
    if isinstance(arg, (int, float)):
        return None, float(arg)
    return None, None


def import_torch_module(
    module,
    example_inputs: tuple[Any, ...],
    *,
    input_names: tuple[str, ...] | None = None,
) -> tuple[FrontendGraph, dict[str, np.ndarray]]:
    """Export a PyTorch nn.Module via `torch.export.export` into FrontendGraph + numpy inputs."""
    import torch
    import torch.fx as fx

    module.eval()
    exported = torch.export.export(module, example_inputs)
    sig = exported.graph_signature
    state_dict = exported.state_dict
    constants_dict = exported.constants

    param_map = dict(sig.inputs_to_parameters)
    buf_map = dict(sig.inputs_to_buffers)
    const_map = dict(sig.inputs_to_lifted_tensor_constants)

    constants: dict[str, np.ndarray] = {}
    inputs: dict[str, tuple[tuple[int, ...], str]] = {}
    runtime_inputs: dict[str, np.ndarray] = {}

    user_idx = 0
    user_input_nodes: list[str] = []

    for node in exported.graph.nodes:
        if node.op != 'placeholder':
            continue
        name = node.name
        if name in param_map:
            t = state_dict[param_map[name]].detach().cpu().float().numpy()
            constants[name] = np.ascontiguousarray(t, dtype='<f4')
        elif name in buf_map:
            t = state_dict[buf_map[name]].detach().cpu().float().numpy()
            constants[name] = np.ascontiguousarray(t, dtype='<f4')
        elif name in const_map:
            t = constants_dict[const_map[name]].detach().cpu().float().numpy()
            constants[name] = np.ascontiguousarray(t, dtype='<f4')
        else:
            shape = _tensor_shape(node)
            dtype = _tensor_dtype(node)
            inputs[name] = (shape, dtype)
            user_input_nodes.append(name)
            arr = example_inputs[user_idx].detach().cpu()
            if dtype == 'bf16':
                runtime_inputs[name] = np.ascontiguousarray(arr.view(torch.uint16).numpy(), dtype='<u2')
            else:
                runtime_inputs[name] = np.ascontiguousarray(arr.float().numpy(), dtype='<f4')
            user_idx += 1

    # Track conv2d input spatial HW from placeholders/nodes
    shapes: dict[str, tuple[int, ...]] = {
        **{k: v[0] for k, v in inputs.items()},
        **{k: tuple(v.shape) for k, v in constants.items()},
    }

    nodes: list[FrontendNode] = []
    output_name = None
    # Track tuple-returning split/chunk nodes so subsequent `operator.getitem` expands cleanly to `slice`
    split_specs: dict[str, tuple[str, int, list[tuple[int, int]]]] = {}
    used_torch_names: set[str] = (
        set(inputs) | set(constants) | {nd.name for nd in exported.graph.nodes}
    )

    def _fresh_torch(stem: str) -> str:
        if stem not in used_torch_names and stem not in constants:
            used_torch_names.add(stem)
            return stem
        idx = 0
        while f'{stem}_{idx}' in used_torch_names or f'{stem}_{idx}' in constants:
            idx += 1
        nm = f'{stem}_{idx}'
        used_torch_names.add(nm)
        return nm

    for node in exported.graph.nodes:
        if node.op == 'placeholder':
            continue
        if node.op == 'output':
            outs = node.args[0]
            if isinstance(outs, (tuple, list)):
                if len(outs) != 1 or not isinstance(outs[0], fx.Node):
                    raise ValueError('Expected a single tensor output from exported PyTorch module')
                output_name = outs[0].name
            elif isinstance(outs, fx.Node):
                output_name = outs.name
            else:
                raise ValueError(f'Unsupported FX output format: {outs!r}')
            continue
        if node.op != 'call_function':
            nodes.append(FrontendNode(f'fx.{node.op}', (), node.name, (), 'fp32'))
            continue

        tgt = str(node.target)
        out = node.name
        if tgt == 'aten.topk.default':
            val = node.meta.get('val')
            if isinstance(val, (tuple, list)) and len(val) >= 1 and hasattr(val[0], 'shape'):
                t_shape = tuple(int(d) for d in val[0].shape)
                t_dtype = 'bf16' if 'bfloat16' in str(val[0].dtype) else 'fp32'
            else:
                raise ValueError(f'Exported FX topk node {node.name!r} lacks tuple shape metadata')
            shapes[out] = t_shape
            k_val = int(node.args[1])
            dim_val = int(node.args[2]) if len(node.args) >= 3 else -1
            largest = bool(node.args[3]) if len(node.args) >= 4 else True
            nodes.append(FrontendNode('topk', (node.args[0].name,), out, t_shape, t_dtype,
                                      attrs={'k': k_val, 'dim': dim_val, 'largest': largest}))
            continue
        if tgt == 'aten.unbind.int':
            src_n = node.args[0].name
            src_sh = shapes[src_n]
            dim_raw = int(node.args[1]) if len(node.args) >= 2 else 0
            dim = dim_raw % len(src_sh)
            total_d = src_sh[dim]
            split_specs[out] = (src_n, dim, [(i, i + 1) for i in range(total_d)])
            continue
        if tgt in ('aten.split.Tensor', 'aten.split_with_sizes.default', 'aten.chunk.default'):
            src_n = node.args[0].name
            src_sh = shapes[src_n]
            dim_raw = int(node.args[2]) if len(node.args) >= 3 else 0
            dim = dim_raw % len(src_sh)
            total_d = src_sh[dim]
            if tgt == 'aten.split_with_sizes.default':
                sizes = [int(s) for s in node.args[1]]
            elif tgt == 'aten.chunk.default':
                chunks = int(node.args[1])
                sz = (total_d + chunks - 1) // chunks
                sizes = [min(sz, max(0, total_d - i * sz)) for i in range(chunks) if i * sz < total_d]
            else:
                sz = int(node.args[1])
                sizes = [min(sz, total_d - i) for i in range(0, total_d, sz)]
            ranges: list[tuple[int, int]] = []
            off = 0
            for sz in sizes:
                ranges.append((off, off + sz))
                off += sz
            split_specs[out] = (src_n, dim, ranges)
            continue

        if tgt == 'aten.max_pool2d_with_indices.default':
            v_meta = node.meta.get('val')
            if isinstance(v_meta, (tuple, list)) and v_meta and hasattr(v_meta[0], 'shape'):
                shape = tuple(int(d) for d in v_meta[0].shape)
                dtype = 'bf16' if 'bfloat16' in str(getattr(v_meta[0], 'dtype', '')) else 'fp32'
            else:
                shape = ()
                dtype = 'fp32'
        else:
            shape = _tensor_shape(node)
            dtype = _tensor_dtype(node)
        shapes[out] = shape

        if tgt == 'aten.linear.default':
            a_n = node.args[0].name
            w_n = node.args[1].name
            b_n = node.args[2].name if len(node.args) >= 3 and isinstance(node.args[2], fx.Node) else None
            inps = (a_n, w_n, b_n) if b_n is not None else (a_n, w_n)
            nodes.append(FrontendNode('linear', inps, out, shape, dtype, attrs={'transB': 1}))
        elif tgt in ('aten.matmul.default', 'aten.mm.default', 'aten.bmm.default'):
            nodes.append(FrontendNode('matmul', (node.args[0].name, node.args[1].name), out, shape, dtype,
                                      attrs={'transB': 0}))
        elif tgt in ('aten.add.Tensor', 'aten.sub.Tensor', 'aten.add.Scalar', 'aten.sub.Scalar',
                     'aten.rsub.Scalar', 'aten.rsub.Tensor'):
            op = tgt.split('.')[1]
            lhs, rhs = node.args[:2]
            # rsub(self, other, alpha) is other - alpha * self.
            if op == 'rsub':
                op, lhs, rhs = 'sub', rhs, lhs
            a0, s0 = _arg_name(lhs, constants)
            a1, s1 = _arg_name(rhs, constants)
            alpha = node.args[2] if len(node.args) > 2 else node.kwargs.get('alpha', 1)
            if type(alpha) not in (int, float) or not np.isfinite(float(alpha)):
                raise ValueError(f'{tgt} requires a finite constant alpha')
            if alpha != 1:
                if a1 is not None:
                    scaled = _fresh_torch(f'{out}_scaled_rhs')
                    shapes[scaled] = shapes[a1]
                    nodes.append(FrontendNode('mul', (a1,), scaled, shapes[scaled], _tensor_dtype(rhs),
                                              attrs={'scalar': float(alpha)}))
                    a1 = scaled
                elif s1 is not None:
                    s1 *= alpha
            if a0 is not None and a1 is not None:
                nodes.append(FrontendNode(op, (a0, a1), out, shape, dtype))
            elif a0 is not None and s1 is not None:
                nodes.append(FrontendNode('add', (a0,), out, shape, dtype, attrs={'scalar': s1 if op == 'add' else -s1}))
            elif s0 is not None and a1 is not None:
                nodes.append(FrontendNode('rsub' if op == 'sub' else 'add', (a1,), out, shape, dtype,
                                          attrs={'scalar': s0}))
            else:
                nodes.append(FrontendNode(tgt, (), out, shape, dtype))
        elif tgt == 'aten.neg.default':
            nodes.append(FrontendNode('mul', (node.args[0].name,), out, shape, dtype, attrs={'scalar': -1.0}))
        elif tgt == 'aten.mul.Tensor':
            a0, s0 = _arg_name(node.args[0], constants)
            a1, s1 = _arg_name(node.args[1], constants)
            if a0 is not None and a1 is not None:
                nodes.append(FrontendNode('mul', (a0, a1), out, shape, dtype))
            elif a0 is not None and s1 is not None:
                nodes.append(FrontendNode('mul', (a0,), out, shape, dtype, attrs={'scalar': s1}))
            elif a1 is not None and s0 is not None:
                nodes.append(FrontendNode('mul', (a1,), out, shape, dtype, attrs={'scalar': s0}))
            else:
                nodes.append(FrontendNode(tgt, (), out, shape, dtype))
        elif tgt == 'aten.div.Tensor':
            a0, s0 = _arg_name(node.args[0], constants)
            a1, s1 = _arg_name(node.args[1], constants)
            if a0 is not None and a1 is not None:
                nodes.append(FrontendNode('div', (a0, a1), out, shape, dtype))
            elif a0 is not None and s1 is not None:
                nodes.append(FrontendNode('div', (a0,), out, shape, dtype, attrs={'scalar': s1}))
            else:
                nodes.append(FrontendNode(tgt, (), out, shape, dtype))
        elif tgt == 'aten.pow.Tensor_Scalar':
            nodes.append(FrontendNode('pow', (node.args[0].name,), out, shape, dtype,
                                      attrs={'exponent': float(node.args[1])}))
        elif tgt == 'aten.mean.dim':
            dims = list(node.args[1]) if len(node.args) >= 2 else [-1]
            keepdim = bool(node.args[2]) if len(node.args) >= 3 else False
            nodes.append(FrontendNode('mean', (node.args[0].name,), out, shape, dtype,
                                      attrs={'dims': dims, 'keepdim': keepdim}))
        elif tgt == 'aten.sum.dim_IntList':
            dims = list(node.args[1]) if len(node.args) >= 2 and node.args[1] is not None else [-1]
            keepdim = bool(node.args[2]) if len(node.args) >= 3 else False
            nodes.append(FrontendNode('sum', (node.args[0].name,), out, shape, dtype,
                                      attrs={'dims': dims, 'keepdim': keepdim}))
        elif tgt in ('aten.abs.default', 'aten.reciprocal.default'):
            nodes.append(FrontendNode(tgt.split('.')[1], (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.repeat_interleave.self_int':
            dim = node.args[2] if len(node.args) > 2 else None
            if dim is None or dim % len(shape) == len(shape) - 1 or node.args[1] <= 0:
                raise ValueError('repeat_interleave requires a positive count on a leading axis')
            nodes.append(FrontendNode('repeat_interleave', (node.args[0].name,), out, shape, dtype,
                                      attrs={'dim': dim % len(shape), 'repeats': int(node.args[1])}))
        elif tgt == 'aten.rsqrt.default':
            nodes.append(FrontendNode('rsqrt', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.sqrt.default':
            nodes.append(FrontendNode('sqrt', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.tanh.default':
            nodes.append(FrontendNode('tanh', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.sigmoid.default':
            nodes.append(FrontendNode('sigmoid', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.silu.default':
            nodes.append(FrontendNode('silu', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.exp.default':
            nodes.append(FrontendNode('exp', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.log.default':
            nodes.append(FrontendNode('log', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.log1p.default':
            nodes.append(FrontendNode('log1p', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.log2.default':
            nodes.append(FrontendNode('log2', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.softplus.default':
            beta_arg = node.args[1] if len(node.args) >= 2 and node.args[1] is not None else node.kwargs.get('beta', 1.0)
            thresh_arg = node.args[2] if len(node.args) >= 3 and node.args[2] is not None else node.kwargs.get('threshold', 20.0)
            beta = float(beta_arg) if beta_arg is not None else 1.0
            thresh = float(thresh_arg) if thresh_arg is not None else 20.0
            nodes.append(FrontendNode('softplus', (node.args[0].name,), out, shape, dtype,
                                      attrs={'beta': beta, 'threshold': thresh}))
        elif tgt == 'aten.relu.default':
            nodes.append(FrontendNode('relu', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.leaky_relu.default':
            slope_arg = node.args[1] if len(node.args) >= 2 and node.args[1] is not None else node.kwargs.get('negative_slope', 0.01)
            slope = float(slope_arg) if slope_arg is not None else 0.01
            nodes.append(FrontendNode('leaky_relu', (node.args[0].name,), out, shape, dtype,
                                      attrs={'negative_slope': slope}))
        elif tgt == 'aten.clamp.default':
            lo_arg = node.args[1] if len(node.args) >= 2 and node.args[1] is not None else node.kwargs.get('min', None)
            hi_arg = node.args[2] if len(node.args) >= 3 and node.args[2] is not None else node.kwargs.get('max', None)
            lo = float(lo_arg) if lo_arg is not None else None
            hi = float(hi_arg) if hi_arg is not None else None
            nodes.append(FrontendNode('clamp', (node.args[0].name,), out, shape, dtype,
                                      attrs={'min': lo, 'max': hi}))
        elif tgt == 'aten.hardtanh.default':
            lo_arg = node.args[1] if len(node.args) >= 2 and node.args[1] is not None else node.kwargs.get('min_val', -1.0)
            hi_arg = node.args[2] if len(node.args) >= 3 and node.args[2] is not None else node.kwargs.get('max_val', 1.0)
            lo = float(lo_arg) if lo_arg is not None else -1.0
            hi = float(hi_arg) if hi_arg is not None else 1.0
            nodes.append(FrontendNode('clamp', (node.args[0].name,), out, shape, dtype,
                                      attrs={'min': lo, 'max': hi}))
        elif tgt == 'aten.relu6.default':
            nodes.append(FrontendNode('clamp', (node.args[0].name,), out, shape, dtype,
                                      attrs={'min': 0.0, 'max': 6.0}))
        elif tgt == 'aten.avg_pool2d.default':
            x_n = node.args[0].name
            in_sh = shapes[x_n]
            ks_raw = node.args[1] if len(node.args) >= 2 else node.kwargs.get('kernel_size', (1, 1))
            ks = tuple(int(v) for v in (ks_raw if isinstance(ks_raw, (list, tuple)) else (ks_raw,)))
            if len(ks) == 1:
                ks = (ks[0], ks[0])
            st_arg = node.args[2] if len(node.args) >= 3 and node.args[2] else node.kwargs.get('stride', ks)
            if not st_arg:
                st_arg = ks
            st = tuple(int(v) for v in (st_arg if isinstance(st_arg, (list, tuple)) else (st_arg,)))
            if len(st) == 1:
                st = (st[0], st[0])
            pad_arg = node.args[3] if len(node.args) >= 4 and node.args[3] is not None else node.kwargs.get('padding', (0, 0))
            pad_v = tuple(int(v) for v in (pad_arg if isinstance(pad_arg, (list, tuple)) else (pad_arg,)))
            pad4 = (pad_v[0], pad_v[1], pad_v[0], pad_v[1]) if len(pad_v) == 2 else (pad_v[0], pad_v[0], pad_v[0], pad_v[0])
            ceil_arg = node.args[4] if len(node.args) >= 5 and node.args[4] is not None else node.kwargs.get('ceil_mode', False)
            ceil_mode = bool(ceil_arg)
            cip_arg = node.args[5] if len(node.args) >= 6 and node.args[5] is not None else node.kwargs.get('count_include_pad', True)
            count_include_pad = bool(cip_arg)
            div_raw = node.args[6] if len(node.args) >= 7 and node.args[6] is not None else node.kwargs.get('divisor_override', None)
            divisor_override = int(div_raw) if div_raw is not None else None
            if (
                len(in_sh) == 4
                and ks == (in_sh[2], in_sh[3])
                and all(p == 0 for p in pad4)
                and (not ceil_mode)
                and (divisor_override is None or divisor_override == ks[0] * ks[1])
            ):
                nodes.append(FrontendNode('mean', (x_n,), out, shape, dtype,
                                          attrs={'dims': [2, 3], 'keepdim': True}))
            elif (
                len(in_sh) == 4
                and (not ceil_mode)
                and (all(p == 0 for p in pad4) or count_include_pad or divisor_override is not None)
                and (divisor_override is None or divisor_override != 0)
            ):
                nodes.append(FrontendNode('avgpool2d', (x_n,), out, shape, dtype, attrs={
                    'input_hw': (int(in_sh[2]), int(in_sh[3])),
                    'kernel': ks, 'stride': st, 'padding': pad4,
                    'count_include_pad': count_include_pad,
                    'divisor_override': divisor_override,
                }))
            else:
                nodes.append(FrontendNode(tgt, (x_n,), out, shape, dtype, attrs=dict(node.kwargs)))
        elif tgt in ('aten.adaptive_avg_pool2d.default', 'aten._adaptive_avg_pool2d.default'):
            x_n = node.args[0].name
            in_sh = shapes[x_n]
            out_hw_raw = node.args[1] if len(node.args) >= 2 else node.kwargs.get('output_size', (1, 1))
            out_hw = tuple(int(v) for v in (out_hw_raw if isinstance(out_hw_raw, (list, tuple)) else (out_hw_raw, out_hw_raw)))
            if len(out_hw) == 1:
                out_hw = (out_hw[0], out_hw[0])
            if len(in_sh) == 4 and out_hw == (1, 1):
                nodes.append(FrontendNode('mean', (x_n,), out, shape, dtype,
                                          attrs={'dims': [2, 3], 'keepdim': True}))
            elif len(in_sh) == 4 and out_hw[0] > 0 and out_hw[1] > 0 and in_sh[2] % out_hw[0] == 0 and in_sh[3] % out_hw[1] == 0:
                sh_a, sw_a = in_sh[2] // out_hw[0], in_sh[3] // out_hw[1]
                nodes.append(FrontendNode('avgpool2d', (x_n,), out, shape, dtype, attrs={
                    'input_hw': (int(in_sh[2]), int(in_sh[3])),
                    'kernel': (sh_a, sw_a), 'stride': (sh_a, sw_a), 'padding': (0, 0, 0, 0),
                    'count_include_pad': True,
                }))
            else:
                nodes.append(FrontendNode(tgt, (x_n,), out, shape, dtype, attrs=dict(node.kwargs)))
        elif tgt in ('aten.max_pool2d_with_indices.default', 'aten.max_pool2d.default'):
            x_n = node.args[0].name
            in_sh = shapes[x_n]
            ks_raw = node.args[1] if len(node.args) >= 2 else node.kwargs.get('kernel_size', (1, 1))
            ks = tuple(int(v) for v in (ks_raw if isinstance(ks_raw, (list, tuple)) else (ks_raw,)))
            if len(ks) == 1:
                ks = (ks[0], ks[0])
            st_arg = node.args[2] if len(node.args) >= 3 and node.args[2] else node.kwargs.get('stride', ks)
            if not st_arg:
                st_arg = ks
            st = tuple(int(v) for v in (st_arg if isinstance(st_arg, (list, tuple)) else (st_arg,)))
            if len(st) == 1:
                st = (st[0], st[0])
            pad_arg = node.args[3] if len(node.args) >= 4 and node.args[3] is not None else node.kwargs.get('padding', (0, 0))
            pad_v = tuple(int(v) for v in (pad_arg if isinstance(pad_arg, (list, tuple)) else (pad_arg,)))
            pad4 = (pad_v[0], pad_v[1], pad_v[0], pad_v[1]) if len(pad_v) == 2 else (pad_v[0], pad_v[0], pad_v[0], pad_v[0])
            dil_arg = node.args[4] if len(node.args) >= 5 and node.args[4] is not None else node.kwargs.get('dilation', (1, 1))
            dil = tuple(int(v) for v in (dil_arg if isinstance(dil_arg, (list, tuple)) else (dil_arg,)))
            if len(dil) == 1:
                dil = (dil[0], dil[0])
            ceil_arg = node.args[5] if len(node.args) >= 6 and node.args[5] is not None else node.kwargs.get('ceil_mode', False)
            ceil_mode = bool(ceil_arg)
            val_sh = shapes.get(out, ())
            if not val_sh and len(in_sh) == 4:
                import math as _math
                ek_h = dil[0] * (ks[0] - 1) + 1
                ek_w = dil[1] * (ks[1] - 1) + 1
                if ceil_mode:
                    oh_m = _math.ceil((in_sh[2] + pad4[0] + pad4[2] - ek_h) / st[0]) + 1
                    ow_m = _math.ceil((in_sh[3] + pad4[1] + pad4[3] - ek_w) / st[1]) + 1
                    if oh_m > 1 and (oh_m - 1) * st[0] >= in_sh[2] + pad4[0]:
                        oh_m -= 1
                    if ow_m > 1 and (ow_m - 1) * st[1] >= in_sh[3] + pad4[1]:
                        ow_m -= 1
                else:
                    oh_m = (in_sh[2] + pad4[0] + pad4[2] - ek_h) // st[0] + 1
                    ow_m = (in_sh[3] + pad4[1] + pad4[3] - ek_w) // st[1] + 1
                val_sh = (in_sh[0], in_sh[1], int(oh_m), int(ow_m))
                shapes[out] = val_sh
            # Fail-closed unless EVERY user of `max_pool2d_with_indices` is `getitem(0)` (rejects BOTH
            # `getitem(1)` AND any whole-tuple consumer / direct return, P1-12)!
            if tgt == 'aten.max_pool2d_with_indices.default':
                only_val_getitem0 = bool(node.users) and all(
                    str(u.target) == '<built-in function getitem>' and len(u.args) >= 2 and int(u.args[1]) == 0
                    for u in node.users
                )
            else:
                only_val_getitem0 = True
            if len(in_sh) == 4 and (not ceil_mode) and only_val_getitem0:
                nodes.append(FrontendNode('maxpool2d', (x_n,), out, val_sh, dtype, attrs={
                    'input_hw': (int(in_sh[2]), int(in_sh[3])),
                    'kernel': ks, 'stride': st, 'padding': pad4, 'dilation': dil,
                }))
            else:
                nodes.append(FrontendNode(tgt, (x_n,), out, val_sh, dtype, attrs=dict(node.kwargs)))
        elif tgt == 'aten.dropout.default':
            training = node.args[2] if len(node.args) > 2 else node.kwargs.get('train', True)
            if training:
                raise ValueError('Only inference dropout is supported')
            nodes.append(FrontendNode('contiguous', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.hardsigmoid.default':
            nodes.append(FrontendNode('hardsigmoid', (node.args[0].name,), out, shape, dtype,
                                      attrs={'alpha': 1.0 / 6.0, 'beta': 0.5}))
        elif tgt == 'aten.hardswish.default':
            nodes.append(FrontendNode('hardswish', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.mish.default':
            nodes.append(FrontendNode('mish', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.argmax.default':
            dim_arg = int(node.args[1]) if len(node.args) >= 2 and node.args[1] is not None else -1
            keepdim = bool(node.args[2]) if len(node.args) >= 3 else False
            nodes.append(FrontendNode('argmax', (node.args[0].name,), out, shape, dtype,
                                      attrs={'dim': dim_arg, 'keepdim': keepdim}))
        elif tgt == 'aten.gelu.default':
            approx = node.kwargs.get('approximate', 'none')
            op_name = 'gelu_tanh' if approx == 'tanh' else 'gelu_erf'
            nodes.append(FrontendNode(op_name, (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.layer_norm.default':
            x_n = node.args[0].name
            w_n = node.args[2].name if len(node.args) >= 3 and isinstance(node.args[2], fx.Node) else None
            b_n = node.args[3].name if len(node.args) >= 4 and isinstance(node.args[3], fx.Node) else None
            eps = float(node.args[4]) if len(node.args) >= 5 else float(node.kwargs.get('eps', 1e-5))
            if w_n is None and b_n is None:
                inps = (x_n,)
            elif b_n is None:
                inps = (x_n, w_n)
            else:
                inps = (x_n, w_n, b_n)
            nodes.append(FrontendNode('layernorm', inps, out, shape, dtype, attrs={'epsilon': eps}))
        elif tgt == 'aten.glu.default':
            x_n = node.args[0].name
            in_sh = shapes[x_n]
            dim_raw = int(node.args[1]) if len(node.args) >= 2 else -1
            dim = dim_raw % len(in_sh)
            half = in_sh[dim] // 2
            a_nm, b_nm, sig_nm = f'{out}_glu_a', f'{out}_glu_b', f'{out}_glu_sig'
            nodes.append(FrontendNode('slice', (x_n,), a_nm, shape, dtype,
                                      attrs={'dim': dim, 'start': 0, 'end': half, 'step': 1}))
            nodes.append(FrontendNode('slice', (x_n,), b_nm, shape, dtype,
                                      attrs={'dim': dim, 'start': half, 'end': 2 * half, 'step': 1}))
            nodes.append(FrontendNode('sigmoid', (b_nm,), sig_nm, shape, dtype))
            nodes.append(FrontendNode('mul', (a_nm, sig_nm), out, shape, dtype))
        elif tgt == 'aten.rms_norm.default':
            x_n = node.args[0].name
            w_n = node.args[2].name if len(node.args) >= 3 and isinstance(node.args[2], fx.Node) else None
            eps = float(node.args[3]) if len(node.args) >= 4 and node.args[3] is not None else 1e-6
            nodes.append(FrontendNode('rmsnorm', (x_n, w_n), out, shape, dtype, attrs={'epsilon': eps}))
        elif tgt == 'aten.group_norm.default':
            x_n = node.args[0].name
            groups = int(node.args[1])
            w_n = node.args[2].name
            b_n = node.args[3].name
            eps = float(node.args[4]) if len(node.args) >= 5 else 1e-5
            nodes.append(FrontendNode('groupnorm', (x_n, w_n, b_n), out, shape, dtype,
                                      attrs={'groups': groups, 'epsilon': eps}))
        elif tgt in ('aten.softmax.int', 'aten._softmax.default'):
            dim = int(node.args[1])
            nodes.append(FrontendNode('softmax', (node.args[0].name,), out, shape, dtype, attrs={'dim': dim}))
        elif tgt in ('aten.view.default', 'aten.reshape.default', 'aten._unsafe_view.default', 'aten.unflatten.int'):
            nodes.append(FrontendNode('view', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.flatten.using_ints':
            nodes.append(FrontendNode('flatten', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.unsqueeze.default':
            nodes.append(FrontendNode('unsqueeze', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.squeeze.dim':
            nodes.append(FrontendNode('squeeze', (node.args[0].name,), out, shape, dtype))
        elif tgt == 'aten.transpose.int':
            nodes.append(FrontendNode('transpose', (node.args[0].name,), out, shape, dtype,
                                      attrs={'dim0': int(node.args[1]), 'dim1': int(node.args[2])}))
        elif tgt == 'aten.permute.default':
            nodes.append(FrontendNode('transpose', (node.args[0].name,), out, shape, dtype,
                                      attrs={'perm': tuple(int(p) for p in node.args[1])}))
        elif tgt == 'aten.expand.default':
            nodes.append(FrontendNode('expand', (node.args[0].name,), out, shape, dtype))
        elif tgt in ('aten._to_copy.default', 'aten.to.dtype', 'aten.type_as.default'):
            # _tensor_dtype normalizes unknown and integer metadata to fp32.
            # Inspect actual FX dtypes before eliding an activation copy.
            src = getattr(node.args[0].meta.get('val'), 'dtype', None)
            dst = getattr(node.meta.get('val'), 'dtype', None)
            requested = node.kwargs.get('dtype')
            if tgt == 'aten.to.dtype' and len(node.args) > 1:
                requested = node.args[1]
            elif tgt == 'aten.type_as.default':
                requested = getattr(node.args[1].meta.get('val'), 'dtype', None)
            activations = (torch.float32, torch.bfloat16)
            if src not in activations or dst not in activations or (requested is not None and requested != dst):
                raise ValueError(f'{tgt} cast cannot be elided (source={src}, target={dst}, requested={requested}). '
                                 'Only float32/bfloat16 activation copies are supported.')
            nodes.append(FrontendNode('contiguous', (node.args[0].name,), out, shape, dtype))
        elif tgt in ('aten.contiguous.default', 'aten.clone.default'):
            nodes.append(FrontendNode('contiguous', (node.args[0].name,), out, shape, dtype))
        elif tgt in ('aten.slice.Tensor', 'aten.slice_copy.Tensor'):
            dim = int(node.args[1]) if len(node.args) >= 2 else 0
            start = int(node.args[2]) if len(node.args) >= 3 and node.args[2] is not None else 0
            end = int(node.args[3]) if len(node.args) >= 4 and node.args[3] is not None else None
            step = int(node.args[4]) if len(node.args) >= 5 and node.args[4] is not None else 1
            nodes.append(FrontendNode('slice', (node.args[0].name,), out, shape, dtype, attrs={
                'dim': dim, 'start': start, 'end': end, 'step': step,
            }))
        elif tgt == 'aten.cat.default':
            tensors = tuple(t.name for t in node.args[0])
            dim = int(node.args[1]) if len(node.args) >= 2 else 0
            nodes.append(FrontendNode('cat', tensors, out, shape, dtype, attrs={'dim': dim}))
        elif tgt == 'aten.stack.default':
            tensors = tuple(t.name for t in node.args[0])
            dim = int(node.args[1]) if len(node.args) >= 2 else 0
            nodes.append(FrontendNode('stack', tensors, out, shape, dtype, attrs={'dim': dim}))
        elif tgt == 'aten.roll.default':
            shifts = tuple(int(s) for s in node.args[1])
            dims = tuple(int(d) for d in node.args[2]) if len(node.args) >= 3 else ()
            nodes.append(FrontendNode('roll', (node.args[0].name,), out, shape, dtype,
                                      attrs={'shifts': shifts, 'dims': dims}))
        elif tgt == 'aten.flip.default':
            dims = tuple(int(d) for d in node.args[1])
            nodes.append(FrontendNode('flip', (node.args[0].name,), out, shape, dtype,
                                      attrs={'dims': dims}))
        elif tgt == 'aten.gather.default':
            dim = int(node.args[1])
            nodes.append(FrontendNode('gather', (node.args[0].name, node.args[2].name), out, shape, dtype,
                                      attrs={'dim': dim}))
        elif tgt == 'aten.index_select.default':
            src_n = node.args[0].name
            dim = int(node.args[1])
            idx_n = node.args[2].name
            idx_arr = constants.get(idx_n)
            if dim == 0 and idx_arr is not None:
                perm = tuple(int(v) for v in idx_arr.reshape(-1).tolist())
                nodes.append(FrontendNode('row_permute', (src_n,), out, shape, dtype, attrs={'perm': perm}))
            else:
                nodes.append(FrontendNode(tgt, (src_n, idx_n), out, shape, dtype, attrs={'dim': dim}))
        elif tgt == '<built-in function getitem>':
            src_tuple = node.args[0].name
            idx = int(node.args[1])
            if src_tuple in split_specs:
                src_n, dim, ranges = split_specs[src_tuple]
                st_i, en_i = ranges[idx]
                nodes.append(FrontendNode('slice', (src_n,), out, shape, dtype,
                                          attrs={'dim': dim, 'start': st_i, 'end': en_i, 'step': 1}))
            elif idx == 0 and any(nd.output == src_tuple and nd.op == 'maxpool2d' for nd in nodes):
                # `aten.max_pool2d_with_indices` returns `(values, indices)`; `[0]` is the pooled tensor!
                nodes.append(FrontendNode('view', (src_tuple,), out, shape, dtype))
            else:
                nodes.append(FrontendNode('getitem', (src_tuple,), out, shape, dtype, attrs={'index': idx}))
        elif tgt == 'aten.scaled_dot_product_attention.default':
            q_n, k_n, v_n = node.args[0].name, node.args[1].name, node.args[2].name
            mask_arg = node.args[3] if len(node.args) >= 4 else node.kwargs.get('attn_mask')
            dropout_p = float(node.args[4]) if len(node.args) >= 5 else float(node.kwargs.get('dropout_p', 0.0))
            is_causal = bool(node.args[5]) if len(node.args) >= 6 else bool(node.kwargs.get('is_causal', False))
            scale_kw = node.kwargs.get('scale')
            enable_gqa = bool(node.kwargs.get('enable_gqa', False))
            q_sh = shapes[q_n]
            k_sh = shapes[k_n]
            if is_causal and (len(q_sh) < 2 or len(k_sh) < 2 or q_sh[-2] != k_sh[-2]):
                raise ValueError('SDPA non-square causal attention is unsupported')
            if mask_arg is not None:
                # Consult original FX metadata before using any FP32-normalized constants.
                mask_val = mask_arg.meta.get('val') if isinstance(mask_arg, fx.Node) else None
                if getattr(mask_val, 'dtype', None) not in (torch.float32, torch.bfloat16):
                    raise ValueError('SDPA requires an additive FLOAT/BFLOAT16 mask. Boolean masks are unsupported.')
                if is_causal:
                    raise ValueError('SDPA cannot combine an attention mask and is_causal')
            if dropout_p != 0.0 or enable_gqa or len(q_sh) != 4 or len(k_sh) != 4 or q_sh[-1] != k_sh[-1]:
                nodes.append(FrontendNode(tgt, (q_n, k_n, v_n), out, shape, dtype, attrs=dict(node.kwargs)))
            else:
                import math as _math
                sc_val = float(scale_kw) if scale_kw is not None else (1.0 / _math.sqrt(float(q_sh[-1])))
                kt_sh = (k_sh[0], k_sh[1], k_sh[3], k_sh[2])
                sc_sh = (q_sh[0], q_sh[1], q_sh[2], k_sh[2])
                kt_nm = f'{out}_sdpa_kt'
                qk_nm = f'{out}_sdpa_qk'
                sc_nm = f'{out}_sdpa_scaled'
                sm_nm = f'{out}_sdpa_probs'
                nodes.append(FrontendNode('transpose', (k_n,), kt_nm, kt_sh, dtype, attrs={'dim0': -2, 'dim1': -1}))
                nodes.append(FrontendNode('matmul', (q_n, kt_nm), qk_nm, sc_sh, dtype, attrs={'transB': 0}))
                nodes.append(FrontendNode('mul', (qk_nm,), sc_nm, sc_sh, dtype, attrs={'scalar': sc_val}))
                sm_in = sc_nm
                if is_causal:
                    cm_nm = f'{out}_sdpa_causal_mask'
                    tq, tk = int(q_sh[2]), int(k_sh[2])
                    tri = np.triu(np.full((1, 1, tq, tk), np.float32(-1e9), dtype='<f4'), k=1)
                    constants[cm_nm] = tri
                    shapes[cm_nm] = tri.shape
                    ma_nm = f'{out}_sdpa_masked'
                    nodes.append(FrontendNode('add', (sm_in, cm_nm), ma_nm, sc_sh, dtype))
                    sm_in = ma_nm
                if isinstance(mask_arg, fx.Node):
                    ma2_nm = f'{out}_sdpa_ext_masked'
                    nodes.append(FrontendNode('add', (sm_in, mask_arg.name), ma2_nm, sc_sh, dtype))
                    sm_in = ma2_nm
                nodes.append(FrontendNode('softmax', (sm_in,), sm_nm, sc_sh, dtype, attrs={'dim': -1}))
                nodes.append(FrontendNode('matmul', (sm_nm, v_n), out, shape, dtype, attrs={'transB': 0}))
        elif tgt == 'aten.conv1d.default':
            x_n = node.args[0].name
            w_n = node.args[1].name
            b_n = node.args[2].name if len(node.args) >= 3 and isinstance(node.args[2], fx.Node) else None
            stride = int(node.args[3][0]) if len(node.args) >= 4 else 1
            pad = int(node.args[4][0]) if len(node.args) >= 5 else 0
            dil = int(node.args[5][0]) if len(node.args) >= 6 else 1
            groups = int(node.args[6]) if len(node.args) >= 7 else 1
            in_shape = shapes[x_n]
            inps = (x_n, w_n, b_n) if b_n is not None else (x_n, w_n)
            nodes.append(FrontendNode('conv1d', inps, out, shape, dtype, attrs={
                'input_len': int(in_shape[2]),
                'stride': stride,
                'padding': pad,
                'dilation': dil,
                'groups': groups,
            }))
        elif tgt == 'aten.conv2d.default':
            x_n = node.args[0].name
            w_n = node.args[1].name
            b_n = node.args[2].name if len(node.args) >= 3 and isinstance(node.args[2], fx.Node) else None
            stride = tuple(int(v) for v in (node.args[3] if len(node.args) >= 4 else (1, 1)))
            pad = tuple(int(v) for v in (node.args[4] if len(node.args) >= 5 else (0, 0)))
            dil = tuple(int(v) for v in (node.args[5] if len(node.args) >= 6 else (1, 1)))
            groups = int(node.args[6]) if len(node.args) >= 7 else 1
            if len(pad) == 2:
                pad4 = (pad[0], pad[1], pad[0], pad[1])
            else:
                pad4 = pad
            in_shape = shapes[x_n]
            inps = (x_n, w_n, b_n) if b_n is not None else (x_n, w_n)
            nodes.append(FrontendNode('conv2d', inps, out, shape, dtype, attrs={
                'input_hw': (int(in_shape[2]), int(in_shape[3])),
                'stride': stride,
                'padding': pad4,
                'dilation': dil,
                'groups': groups,
            }))
        elif tgt in ('aten.upsample_nearest2d.vec', 'aten.upsample_nearest2d.default'):
            x = node.args[0].name
            ishape = shapes[x]
            # Exact positive integer nearest-neighbor 2D upsampling
            scales = node.args[2:] if len(node.args) > 2 else ()
            if tgt.endswith('.vec') and scales and isinstance(scales[0], (list, tuple)):
                scales = tuple(scales[0])
            scales = tuple(float(v) for v in scales if v is not None)
            input_hw = tuple(ishape[-2:])
            output_hw = tuple(shape[-2:])
            integral = all(o >= i and o % i == 0 for i, o in zip(input_hw, output_hw))
            inferred = tuple(o // i for i, o in zip(input_hw, output_hw))
            if len(shape) == 4 and shape[:2] == ishape[:2] and integral and (not scales or inferred == scales):
                nodes.append(FrontendNode('nearest_nchw', (x,), out, shape, dtype,
                                          attrs={'input_hw': input_hw, 'scale_hw': inferred}))
            else:
                nodes.append(FrontendNode(tgt, (x,), out, shape, dtype))
        elif tgt == 'aten.batch_norm.default':
            x_node = node.args[0]
            x_n = x_node.name
            w_node = node.args[1] if len(node.args) >= 2 and isinstance(node.args[1], fx.Node) else None
            b_node = node.args[2] if len(node.args) >= 3 and isinstance(node.args[2], fx.Node) else None
            mean_node = node.args[3] if len(node.args) >= 4 and isinstance(node.args[3], fx.Node) else None
            var_node = node.args[4] if len(node.args) >= 5 and isinstance(node.args[4], fx.Node) else None
            training = bool(node.args[5]) if len(node.args) >= 6 else False
            eps = float(node.args[7]) if len(node.args) >= 8 else float(node.kwargs.get('eps', 1e-5))
            if (
                not training
                and mean_node is not None and var_node is not None
                and mean_node.name in constants and var_node.name in constants
                and (w_node is None or w_node.name in constants)
                and (b_node is None or b_node.name in constants)
            ):
                mean_arr = constants[mean_node.name].astype(np.float32).reshape(-1)
                var_arr = constants[var_node.name].astype(np.float32).reshape(-1)
                gamma_arr = (
                    constants[w_node.name].astype(np.float32).reshape(-1)
                    if w_node is not None else np.ones_like(mean_arr)
                )
                beta_arr = (
                    constants[b_node.name].astype(np.float32).reshape(-1)
                    if b_node is not None else np.zeros_like(mean_arr)
                )
                factor = gamma_arr / np.sqrt(var_arr + eps)
                if (
                    nodes and nodes[-1].output == x_n
                    and nodes[-1].op in ('conv2d', 'conv1d')
                    and len(x_node.users) == 1
                    and nodes[-1].inputs[1] in constants
                ):
                    conv_nd = nodes.pop()
                    w_arr = constants[conv_nd.inputs[1]].astype(np.float32)
                    b_arr = (
                        constants[conv_nd.inputs[2]].astype(np.float32).reshape(-1)
                        if len(conv_nd.inputs) >= 3 and conv_nd.inputs[2] in constants
                        else np.zeros(w_arr.shape[0], dtype=np.float32)
                    )
                    w_shape_bcast = (-1, 1, 1, 1) if w_arr.ndim == 4 else (-1, 1, 1)
                    wn = _fresh_torch(f'{out}__bn_w')
                    bn = _fresh_torch(f'{out}__bn_b')
                    constants[wn] = np.ascontiguousarray(w_arr * factor.reshape(w_shape_bcast), dtype='<f4')
                    constants[bn] = np.ascontiguousarray((b_arr - mean_arr) * factor + beta_arr, dtype='<f4')
                    nodes.append(FrontendNode(conv_nd.op, (conv_nd.inputs[0], wn, bn), out, shape, dtype, attrs=conv_nd.attrs))
                else:
                    in_sh = shapes.get(x_n, shape)
                    b_sh = (1, -1, 1, 1) if len(in_sh) == 4 else ((1, -1, 1) if len(in_sh) == 3 else (1, -1))
                    sc_n = _fresh_torch(f'{out}__bn_sc')
                    sh_n = _fresh_torch(f'{out}__bn_sh')
                    mid_n = _fresh_torch(f'{out}__bn_mul')
                    constants[sc_n] = np.ascontiguousarray(factor.reshape(b_sh), dtype='<f4')
                    constants[sh_n] = np.ascontiguousarray((beta_arr - mean_arr * factor).reshape(b_sh), dtype='<f4')
                    shapes[mid_n] = shape
                    nodes.append(FrontendNode('mul', (x_n, sc_n), mid_n, shape, dtype))
                    nodes.append(FrontendNode('add', (mid_n, sh_n), out, shape, dtype))
            else:
                arg_nodes = tuple(a.name for a in node.args if isinstance(a, fx.Node))
                nodes.append(FrontendNode(tgt, arg_nodes, out, shape, dtype, attrs=dict(node.kwargs)))
        elif tgt == 'aten.erf.default':
            nodes.append(FrontendNode('erf', (node.args[0].name,), out, shape, dtype))
        else:
            # Preserve unknown ATen op explicitly so canonicalizer reports exact gap (no CPU fallback)
            arg_nodes = tuple(a.name for a in node.args if isinstance(a, fx.Node))
            nodes.append(FrontendNode(tgt, arg_nodes, out, shape, dtype, attrs=dict(node.kwargs)))

    if output_name is None:
        raise ValueError('Exported PyTorch graph has no output node')
    return FrontendGraph(inputs, constants, nodes, output_name, source_frontend='torch.export'), runtime_inputs
