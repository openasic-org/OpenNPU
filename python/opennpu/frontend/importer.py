"""Statically bind examples, preflight, and call the shipped importers."""
from dataclasses import replace
import importlib.util
import math
from pathlib import Path
import sys
import tempfile

import numpy as np
from .ops import Diagnostic, extract, preflight
from opennpu.scheduler.partitioner import compile_stages


def arrays(source, names):
    if not source:
        return {}
    if source.suffix == '.npy' and len(names) == 1:
        result = {next(iter(names)): np.load(source, allow_pickle=False)}
    elif source.suffix == '.npz':
        with np.load(source, allow_pickle=False) as items:
            result = {k: items[k] for k in items.files}
    else:
        raise ValueError('use one .npy or an .npz keyed by input name')
    if result.keys() != set(names) or any(a.dtype.kind != 'f' or not np.isfinite(a).all()
                                         for a in result.values()):
        raise ValueError(f'expected finite floating inputs named {list(names)}')
    return result


def bounded(dims):
    if not dims or min(dims) < 1 or math.prod(dims) > 2**26:
        raise ValueError('provide bounded static shape or --inputs example.npz')
    return tuple(dims)


def onnx_import(path, inputs, work):
    import onnx
    from opennpu.frontend.onnx import import_onnx_to_frontend
    model = onnx.load(path, load_external_data=False)
    preflight(model)
    if model.functions or any(t.data_location == onnx.TensorProto.EXTERNAL for t in model.graph.initializer):
        raise ValueError('inline local functions and external initializers first')
    weights = {t.name for t in model.graph.initializer}
    external = {x.name:x for x in model.graph.input if x.name not in weights}
    examples = inputs if isinstance(inputs, dict) else arrays(inputs, external)
    for name, info in external.items():
        t = info.type.tensor_type
        if t.elem_type not in (1,10,16):
            raise ValueError(f'{name}: only floating graph inputs supported')
        dims = [d.dim_value for d in t.shape.dim]
        if name in examples:
            shape = bounded(examples[name].shape)
            if len(shape) != len(dims) or any(d and d != v for d,v in zip(dims,shape)):
                raise ValueError(f'{name}: shape mismatch')
            for d, val in zip(t.shape.dim, shape):
                d.dim_value = val
        else:
            examples[name] = np.zeros(bounded(dims), np.float32)
    # ONNX requires topological order. Preserve source order among independent nodes.
    ready = weights | set(external) | {''}
    pending, ordered = list(model.graph.node), []
    while pending:
        deferred = []
        for n in pending:
            if ready.issuperset(n.input):
                ordered.append(n)
                ready.update(n.output)
            else:
                deferred.append(n)
        if len(deferred) == len(pending):
            raise ValueError('cyclic or unbound ONNX graph')
        pending = deferred
    del model.graph.node[:]
    model.graph.node.extend(ordered)
    onnx.checker.check_model(model)
    bound = work / 'bound.onnx'
    onnx.save(onnx.shape_inference.infer_shapes(model), bound)
    graph = import_onnx_to_frontend(bound, examples)
    # Exporters use path-like SSA names. Keep external bindings intact, but
    # give private values portable identifiers before emitting diagnostics.
    used = set(graph.inputs) | set(graph.constants) | {n.output for n in graph.nodes}
    names = {}
    for i, node in enumerate(graph.nodes):
        if not node.output.isidentifier() or not node.output.isascii():
            name = f'value_{i}'
            while name in used:
                name += '_'
            names[node.output] = name
            used.add(name)
    if names:
        nodes = [replace(n, inputs=tuple(names.get(x, x) for x in n.inputs),
                         output=names.get(n.output, n.output)) for n in graph.nodes]
        graph = replace(graph, nodes=nodes, output=names.get(graph.output, graph.output))
    return graph, examples


def load_module(spec):
    path, _, factory = spec.rpartition(':')
    if not path or not factory.isidentifier():
        raise ValueError('use --torch path/to/trusted.py:Factory')
    path = Path(path).resolve()
    module_spec = importlib.util.spec_from_file_location('opennpu_user_model', path)
    module = importlib.util.module_from_spec(module_spec)
    sys.path.insert(0, str(path.parent))
    sys.modules[module_spec.name] = module
    try:
        module_spec.loader.exec_module(module)
        return getattr(module, factory)().cpu().eval()
    finally:
        sys.path.pop(0)


def build(args, work, dest):
    if args.onnx:
        graph, inputs = onnx_import(args.onnx, args.inputs, work)
        return compile_stages(graph, inputs, dest, args)
    import torch
    from opennpu.frontend.torch import import_torch_module
    torch.set_num_threads(1)
    torch.manual_seed(0)
    module = load_module(args.torch)
    if not args.input_shape:
        raise ValueError('--torch needs --input-shape, e.g. 16,64')
    dims = bounded([int(d) for d in args.input_shape.split(',')])
    x = arrays(args.inputs, ['x']).get('x')
    if x is None:
        x = np.zeros(dims, dtype=np.float32)
    if x.shape != dims:
        raise ValueError('example shape differs from --input-shape')
    tensor = torch.from_numpy(np.ascontiguousarray(x, dtype=np.float32))
    bad = []
    if args.torch_route != 'onnx':
        try:
            supported = extract()['torch']
            trace = torch.export.export(module, (tensor,))
            bad = [dict(node=n.name, op=str(n.target)) for n in trace.graph.nodes
                   if n.op == 'call_function' and str(n.target) not in supported]
            if bad:
                raise Diagnostic(frontend='torch', unsupported=bad, supported=supported)
            graph, inputs = import_torch_module(module, (tensor,))
            with tempfile.TemporaryDirectory(dir=work) as temp:
                result = compile_stages(graph, inputs, Path(temp), args)
                if dest.exists() and dest.is_dir() and not any(dest.iterdir()):
                    dest.rmdir()
                Path(temp).rename(dest)
                return result
        except (ValueError, RuntimeError, TypeError, KeyError, IndexError, AssertionError) as exc:
            if args.torch_route == 'direct':
                raise
            direct_error = str(exc)[:350]
    else:
        direct_error = 'ONNX requested'
    bridge = work / 'export.onnx'
    try:
        torch.onnx.export(module, (tensor,), bridge, input_names=['x'], output_names=['output'],
                          opset_version=17, dynamo=False)
        graph, inputs = onnx_import(bridge, {'x': x}, work)
        return compile_stages(graph, inputs, dest, args)
    except Diagnostic as exc:
        exc.report.update(torch_unsupported=bad, direct_error=direct_error)
        raise
    except Exception as exc:
        raise Diagnostic(frontend='torch', unsupported=bad, supported=extract()['torch'],
                         direct_error=direct_error, bridge_error=str(exc)[:700]) from exc
