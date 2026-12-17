"""Cut the imported SSA graph only at single-result boundaries.

Import once so constant expressions, aliases and frontend fusions stay intact.
No model identifiers, tensor values or saved images influence cut selection.
"""
from dataclasses import replace
from pathlib import Path
import shutil
import tempfile

from opennpu import manifest as metadata
from opennpu.isa.profile import DEFAULT_PROFILE, SHELL_HZ
from opennpu.bundle import dump, verify_stage, unpack, make_plan, check_stage


def live_graph(graph):
    needed = {graph.output}
    nodes = []
    for node in reversed(graph.nodes):
        if node.output in needed:
            nodes.append(node)
            needed.remove(node.output)
            needed.update(n for n in node.inputs if n)
    missing = needed - graph.inputs.keys() - graph.constants.keys()
    if missing or not nodes:
        raise ValueError(f'No executable topological graph or unbound tensors {sorted(missing)}')
    return nodes[::-1]


def candidates(nodes, start, stop, users):
    live = set()
    result = []
    for i in range(start, stop):
        for x in nodes[i].inputs:
            if users.get(x) == i:
                live.discard(x)
        live.add(nodes[i].output)
        if len(live) == 1:
            result.append(i + 1)
    return result[::-1]


def flatten_pointwise(cut, incoming):
    # A pointwise island after spatial operators loses the conv-specific NCHW
    # marker. Preserve the same H*W by C layout on both sides of such a cut.
    import numpy as np
    shape = tuple(cut.nodes[-1].shape)
    allowed = {'relu','silu','add','mul','neg','sigmoid','tanh','gelu_erf','gelu_tanh'}
    if (len(shape) != 4 or shape[0] != 1 or cut.constants or
            any(n.op not in allowed or tuple(n.shape) != shape for n in cut.nodes)
            or any(tuple(v.shape) != shape for v in incoming.values())):
        return cut, incoming, None
    flat = (shape[2]*shape[3],shape[1])
    graph = replace(cut, inputs={k:(flat,dt) for k,(_,dt) in cut.inputs.items()},
                    nodes=[replace(n, shape=flat) for n in cut.nodes])
    return graph, {k:np.ascontiguousarray(v.transpose(0,2,3,1).reshape(flat))
                   for k,v in incoming.items()}, list(shape)


def _stage_reference(cut, incoming, weight_quant, precision):
    """Evaluate the imported cut before page construction, independent of its image."""
    from opennpu.frontend.canonical import canonicalize_to_graph_ir, evaluate_exact_reference
    from opennpu.lowering.graph_planner import should_keep_matmul_fp32_out

    graph = canonicalize_to_graph_ir(
        cut, incoming, hw_profile=DEFAULT_PROFILE, weight_quant=weight_quant,
        device_keep_matmul_fp32_out=should_keep_matmul_fp32_out(
            hw_profile=DEFAULT_PROFILE, v9_precision=precision),
    )
    return evaluate_exact_reference(graph).tobytes()


def compile_stages(graph, inputs, out, args):
    from opennpu.verifier.symmem import FormalVerificationError
    from opennpu.lowering.driver import compile_frontend_graph
    from opennpu.frontend.canonical import FrontendGraph
    nodes = live_graph(graph)
    users = {name: i for i, node in enumerate(nodes) for name in node.inputs}
    users[graph.output] = len(nodes)
    shapes = dict(graph.inputs)
    shapes.update({n.output: (n.shape, n.dtype) for n in nodes})
    values = dict(inputs)
    # Boundaries have portable identifiers even when FX/ONNX uses absolute-looking names.
    aliases = {n: n if n.isidentifier() and n.isascii() and not n.startswith('slot_')
               else f'slot_{i}' for i, n in enumerate(inputs)}
    producer = {}
    entries = []
    start = 0
    while start < len(nodes):
        stop = min(start + args.max_stage_ops, len(nodes))
        if args.partition == 'single' and stop != len(nodes):
            raise ValueError('single graph exceeds --max-stage-ops')
        failures = []
        stage_id = f'stage_{len(entries):03d}'
        for end in candidates(nodes, start, stop, users):
            if args.partition == 'single' and end != len(nodes):
                continue
            group = nodes[start:end]
            result = group[-1].output
            local = {n.output for n in group}
            used = dict.fromkeys(x for n in group for x in n.inputs if x and x not in local)
            boundary = [x for x in used if x not in graph.constants]
            params = {x: graph.constants[x] for x in used if x in graph.constants}
            mapping = {x: aliases[x] for x in boundary}
            if any(v != k and v in local | set(params) for k,v in mapping.items()):
                raise ValueError('reserved boundary name collision')
            sources = {mapping[x]: producer.get(x) for x in boundary}
            incoming = {mapping[x]: values[x] for x in boundary}
            cut = FrontendGraph({mapping[x]: shapes[x] for x in boundary}, params,
                                [replace(n, inputs=tuple(mapping.get(x, x) for x in n.inputs))
                                 for n in group], result, graph.source_frontend)
            cut, incoming, spatial = flatten_pointwise(cut, incoming)
            with tempfile.TemporaryDirectory(dir=out) as temp:
                built = Path(temp)
                try:
                    weight_quant = 'w4_g32' if args.quant == 'w4g32' else 'bf16'
                    precision = 'int8' if args.quant == 'int8' else 'bf16'
                    reference = _stage_reference(cut, incoming, weight_quant, precision)
                    compile_frontend_graph(
                        cut, incoming, built, target_name='cross-x', hw_profile=DEFAULT_PROFILE,
                        schedule_mode='s5', shell_hz=SHELL_HZ, emit_reference=True,
                        weight_quant=weight_quant, v9_precision=precision)
                    if (built / 'expected.bin').read_bytes() != reference:
                        raise ValueError('compiled reference differs from the pre-lowering result')
                    task = metadata.read_doc(built / 'task.json')
                    # Canonicalization flattens batch-one and spatial outputs.
                    # Restore the graph rank when it matches a runtime layout.
                    shape = list(group[-1].shape)
                    logical = task['logical_output_shape']
                    if len(shape) == 3 and shape[0] == 1 and shape[1:] == logical:
                        task['logical_output_shape'] = shape
                    elif (len(shape) == 4 and shape[0] == 1 and
                          [shape[2]*shape[3], shape[1]] == logical):
                        task['logical_output_shape'] = shape
                    elif shape and shape != logical:
                        raise ValueError(f'unsupported output layout {logical} for {shape}')
                    if spatial:
                        for item in task['inputs']:
                            item['logical_shape'] = spatial
                    if spatial or task['logical_output_shape'] != logical:
                        dump(built / 'task.json', task)
                    if task['image_bytes'] > args.max_stage_bytes:
                        raise ValueError(f"image {task['image_bytes']} exceeds --max-stage-bytes")
                    diag = metadata.read_doc(built / 'diagnostics.json')
                    if diag['host_cpu_fallback_used'] or not diag['passed']:
                        raise ValueError('compiler did not produce a hardware-only schedule')
                    report = verify_stage(built)
                    check_stage(built, task, report)
                    actual = {x['name'] for x in task['inputs']}
                    if actual != set(incoming):
                        raise ValueError(f'unbound stage inputs {actual ^ set(incoming)}')
                    output = unpack(reference, task)
                except (ValueError, RuntimeError, OverflowError, KeyError, IndexError, AssertionError,
                        NotImplementedError, TypeError, FormalVerificationError) as exc:
                    failures.append(f'{start}:{end} {type(exc).__name__} {str(exc)[:400]}')
                    continue
                dest = out / 'stages' / stage_id
                dest.mkdir(parents=True)
                for filename in ('image.bin','task.json','expected.bin'):
                    shutil.copyfile(built / filename, dest / filename)
                dump(dest / 'symmem.json', report)
                dump(dest / 'schedule.json', {k: diag[k] for k in
                     ('weight_quant','v9_precision','hw_profile','host_cpu_fallback_used',
                      'schedule_mode','matrix') if k in diag})
                entries.append(dict(stage_id=stage_id, sources=sources, ops=[n.op for n in group]))
                values[result] = output
                producer[result] = stage_id
                aliases[result] = f'slot_{len(inputs)+len(entries)}'
                for x in boundary:
                    if users.get(x, end) < end:
                        values.pop(x, None)
                start = end
                break
        else:
            raise ValueError(f'No legal cut at {start} ({nodes[start].op}). '
                             + ' | '.join(list(dict.fromkeys(failures[:2] + failures[-1:]))))
    if len(entries) == 1:
        (out / 'stages/stage_000').rename(out / 'stages/main')
        entries[0]['stage_id'] = 'main'
    names = [f"stages/{row['stage_id']}/task.json" for row in entries]
    manifest = dict(schema=metadata.SCHEMA, target='opennpu_v1', model='onnx',
                    stages=names, source=graph.source_frontend, quant=args.quant,
                    input_names={k: aliases[k] for k in inputs}, bindings=entries,
                    recipe=args.recipe, tiny=args.tiny)
    # Arbitrary external names are data, never file names. Preserve their exact UTF-8 bytes.
    manifest['input_names'] = {k.encode().hex():v for k,v in manifest['input_names'].items()}
    dump(out / metadata.MANIFEST, manifest)
    for path, plan in make_plan(out, manifest).items():
        dump(out / path, plan)
    (out / 'SHA256SUMS').write_text(''.join(f'{metadata.digest(p)}  {rel}\n' for rel,p in metadata.files(out)))
    return manifest
