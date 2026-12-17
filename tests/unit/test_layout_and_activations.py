"""Compare logical bundle outputs with unmodified CPU models.

Set OPENNPU_SIM to a Verilator executable to check live stage edges too.
"""
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest

import numpy as np

from opennpu import compile_model, verify_bundle
from opennpu.board.runtime import unpack_output_bytes
from opennpu.frontend.ops import Diagnostic
from opennpu.frontend.reference import Reference
from opennpu.verifier.capture import capture


def classifier():
    import torch
    from torch import nn
    torch.manual_seed(42)
    return nn.Sequential(
        nn.Conv2d(1, 6, 5), nn.ReLU(), nn.MaxPool2d(2),
        nn.Conv2d(6, 16, 5), nn.ReLU(), nn.MaxPool2d(2),
        nn.Flatten(1), nn.Linear(256, 120), nn.ReLU(),
        nn.Linear(120, 84), nn.ReLU(), nn.Linear(84, 10),
    )


def spatial():
    import torch
    from torch import nn
    torch.manual_seed(42)
    return nn.Sequential(nn.Conv2d(3, 7, 3), nn.Flatten(1))


def pooled():
    import torch
    from torch import nn
    torch.manual_seed(42)
    return nn.Sequential(nn.Conv2d(3, 32, 3), nn.AdaptiveAvgPool2d(2),
                         nn.Flatten(1), nn.Linear(128, 16))


def pointwise():
    import torch
    from torch import nn

    class Projection(nn.Module):
        def __init__(self):
            super().__init__()
            self.conv = nn.Conv2d(3, 16, 3)
            self.drop = nn.Dropout()
            self.fc = nn.Linear(384, 16, bias=False)

        def forward(self, x):
            flat = self.conv(x).view(1, -1)
            return self.fc(self.drop(flat.relu()) * 0.75)

    torch.manual_seed(42)
    return Projection()


def scaled():
    import torch
    from torch import nn

    class Scale(nn.Module):
        def __init__(self):
            super().__init__()
            self.register_buffer("factor", torch.linspace(0.1, 1.5, 384))

        def forward(self, x):
            return x * self.factor

    torch.manual_seed(42)
    return nn.Sequential(nn.Conv2d(3, 16, 3), nn.Flatten(1), Scale(), nn.Linear(384, 16, bias=False))


def hard_mlp():
    import torch
    from torch import nn
    torch.manual_seed(42)
    layers = []
    for _ in range(4):
        layers.extend([nn.Linear(64, 64, bias=False), nn.Hardswish()])
    return nn.Sequential(*layers)


def squeeze_excite():
    import torch
    from torch import nn
    from torch.nn import functional as F

    class Block(nn.Module):
        def __init__(self):
            super().__init__()
            self.dw = nn.Conv2d(32, 32, 3, padding=1, groups=32)
            self.pool = nn.AdaptiveAvgPool2d(1)
            self.reduce = nn.Conv2d(32, 32, 1)
            self.expand = nn.Conv2d(32, 32, 1)
            self.project = nn.Conv2d(32, 32, 1)

        def forward(self, x):
            z = F.hardswish(self.dw(x))
            gate = self.expand(self.reduce(self.pool(z)).relu())
            return F.hardswish(self.project(z * F.hardsigmoid(gate)))

    torch.manual_seed(42)
    return Block()


def hard_swish():
    from torch import nn
    return nn.Hardswish()


def hard_sigmoid():
    from torch import nn
    return nn.Hardsigmoid()


def ordered():
    from torch import nn
    return nn.Sequential(spatial(), nn.Softmax(dim=1))


def column_product():
    import torch
    from torch import nn

    class Product(nn.Module):
        def __init__(self):
            super().__init__()
            self.register_buffer('coeff', torch.arange(1, 49).float().reshape(1, 48))

        def forward(self, x):
            return x * self.coeff - self.coeff

    return Product()


def kv_repeat():
    from torch import nn

    class Repeat(nn.Module):
        def forward(self, x):
            return x.repeat_interleave(3, dim=1)

    return Repeat()


def kv_expand():
    from torch import nn

    class Expand(nn.Module):
        def forward(self, x):
            return x.unsqueeze(2).expand(-1, -1, 3, -1, -1).reshape(1, 6, 5, 16)

    return Expand()


def audio():
    import torch
    torch.manual_seed(3)
    return torch.nn.Conv1d(8, 12, 3, stride=2, padding=1)


def global_pool():
    from torch import nn
    return nn.AdaptiveAvgPool2d(1)


def spatial_mean():
    from torch import nn

    class Mean(nn.Module):
        def forward(self, x):
            return x.mean((2, 3))

    return Mean()


def projection():
    import torch
    torch.manual_seed(0)
    return torch.nn.Linear(96, 128, bias=False)


class LayoutContractTests(unittest.TestCase):
    def test_tolerance_preserves_physical_verdict(self):
        a = np.array([1.0, -1.0], dtype=np.float32)
        b = np.nextafter(a, np.float32(2.0))
        metrics = Reference('cosine').compare(a, b, exact=False)
        self.assertTrue(metrics['passed'])
        self.assertFalse(metrics['exact'])
        self.assertGreater(metrics['psnr_db'], 120)
        self.assertFalse(Reference().compare(a, b, exact=False)['passed'])
        self.assertFalse(Reference('cosine', max_abs_diff=0).compare(a, b, exact=False)['passed'])

    def test_unpack_drops_padding_before_reshape(self):
        data = np.array([[1, 4, 99, 99], [2, 5, 99, 99], [3, 6, 99, 99]], dtype='<f4')
        task = dict(output_bytes=data.nbytes, output_dtype='fp32', physical_output_shape=[3, 4],
                    logical_output_shape=[1, 2, 3], spatial_output_shape=[1, 2, 1, 3])
        np.testing.assert_array_equal(unpack_output_bytes(data.tobytes(), task), [[[1, 2, 3], [4, 5, 6]]])
        for malformed in ([1, 2, 2, 2], [1, 3, 1, 2], [2, 1, 1, 3]):
            with self.assertRaises(ValueError):
                unpack_output_bytes(data.tobytes(), dict(task, spatial_output_shape=malformed))

    def test_hard_swish_program_and_breakpoints(self):
        from opennpu.frontend.lowlevel import build_v10_vstream_unary_imem, eval_vpu_unary
        _, meta = build_v10_vstream_unary_imem('hardswish')
        self.assertFalse(meta.get('pwl64'))
        x = np.array([-4, -3, -1, -1e-5, 0, 1e-5, 3, 4], dtype='<f4')
        actual = eval_vpu_unary(x.view('<u4'), mode='hardswish').view('<f4')
        np.testing.assert_allclose(actual, x * np.clip(x + 3, 0, 6) / 6, rtol=2e-7)


@unittest.skipUnless(importlib.util.find_spec('torch') and importlib.util.find_spec('onnx'),
                     'requires torch and onnx')
class ModelTests(unittest.TestCase):
    def compare(self, factory, shape, routes=('direct',), scale=1.0, limit=512, sample=None):
        import torch
        torch.manual_seed(17)
        x = torch.randn(shape) * scale if sample is None else sample
        model = factory().eval()
        with torch.no_grad():
            target = model(x).numpy()
        for route in routes:
            with self.subTest(model=factory.__name__, route=route), tempfile.TemporaryDirectory() as tmp:
                work = Path(tmp)
                bundle = work / 'bundle'
                np.save(work / 'x.npy', x.numpy())
                if route == 'onnx':
                    torch.onnx.export(model, (x,), work / 'model.onnx', input_names=['x'],
                                      output_names=['output'], opset_version=17, dynamo=False)
                    source = dict(onnx=work / 'model.onnx')
                else:
                    source = dict(torch=f'{__file__}:{factory.__name__}', input_shape=','.join(map(str, shape)),
                                  torch_route='onnx' if route == 'bridge' else 'direct')
                torch.compiler.reset()
                compile_model(**source, inputs=work / 'x.npy', quant='bf16', out=bundle, max_stage_ops=limit)
                self.assertTrue(verify_bundle(bundle, strict=True)['verified'])
                manifest = json.loads((bundle / 'bundle_manifest.json').read_text())
                if limit < 512:
                    self.assertGreater(len(manifest['stages']), 1)
                last = bundle / manifest['stages'][-1]
                expected = unpack_output_bytes(last.with_name('expected.bin').read_bytes(),
                                               json.loads(last.read_text()))
                self.check_fp32(expected, target)
                if os.environ.get('OPENNPU_SIM'):
                    observations = {}
                    policy = Reference('cosine', 0.99999)
                    capture({'test': bundle}, os.environ['OPENNPU_SIM'], observations, policy=policy)
                    actual, ref = observations['test']
                    self.assertTrue(policy.compare(actual, ref, exact=np.array_equal(actual, ref))['passed'])
                    self.check_fp32(actual, target)

    def check_fp32(self, actual, target):
        self.assertEqual(actual.shape, target.shape)
        a, b = actual.ravel().astype(float), target.ravel().astype(float)
        self.assertGreaterEqual(a @ b / (np.linalg.norm(a) * np.linalg.norm(b)), 0.9999)
        self.assertLess(np.sqrt(np.mean((a - b)**2)) / np.max(abs(b)), 10**(-50 / 20))

    def test_w4_partial_group(self):
        import torch
        torch.compiler.reset()
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            bundle = work / 'bundle'
            x = np.random.default_rng(17).standard_normal((17, 96), dtype=np.float32)
            np.save(work / 'x.npy', x)
            compile_model(torch=f'{__file__}:projection', torch_route='direct',
                          input_shape='17,96', inputs=work / 'x.npy', quant='w4g32', out=bundle)
            self.assertTrue(verify_bundle(bundle, strict=True)['verified'])
            doc = json.loads((bundle / 'bundle_manifest.json').read_text())
            stage = (bundle / doc['stages'][0]).parent
            stats = json.loads((stage / 'schedule.json').read_text())['matrix']['real_w8a8_int8']
            self.assertGreater(stats['final_w4_op2_count'], 0)
            self.assertEqual(stats['final_bf16_op2_count'], 0)
            if os.environ.get('OPENNPU_SIM'):
                obs = {}
                report = capture({'test': bundle}, os.environ['OPENNPU_SIM'], obs, policy=Reference('cosine'))
                self.assertTrue(report['passed'])
                actual = obs['test'][0]
                with torch.no_grad():
                    target = projection()(torch.from_numpy(x)).numpy()
                self.assertEqual(actual.shape, target.shape)
                self.assertGreater(Reference().compare(actual, target, exact=False)['cosine'], 0.99)

    def test_broadcast_and_layouts(self):
        for factory, shape in ((column_product, (17, 1)), (audio, (1, 8, 17)),
                               (kv_repeat, (1, 2, 1, 16)), (kv_repeat, (1, 2, 5, 16)),
                               (kv_expand, (1, 2, 5, 16)),
                               (global_pool, (1, 13, 5, 7)), (spatial_mean, (1, 13, 5, 7))):
            self.compare(factory, shape, ('direct', 'onnx'))

    def test_standalone_math(self):
        import torch
        from opennpu.frontend.canonical import canonicalize_to_graph_ir, evaluate_exact_reference
        from opennpu.frontend.torch import import_torch_module

        class Unary(torch.nn.Module):
            def __init__(self, fn):
                super().__init__()
                self.fn = fn

            def forward(self, x):
                return self.fn(x)

        x = torch.linspace(0.125, 3, 80).reshape(5, 16)
        for fn in (torch.sqrt, torch.rsqrt, torch.reciprocal, torch.erf, torch.abs,
                   lambda t: t ** 2, lambda t: t ** 0.5, lambda t: t ** -0.5,
                   lambda t: t / (t + 1), lambda t: t / 2):
            model = Unary(fn)
            graph, inputs = import_torch_module(model, (x,))
            target = model(x).numpy()
            ref = evaluate_exact_reference(canonicalize_to_graph_ir(graph, inputs))
            np.testing.assert_allclose(ref.view('<f4'), target, atol=0.004)
            if os.environ.get('OPENNPU_SIM'):
                self.compare(lambda: model, (5, 16), ('onnx',), sample=x)

    def test_unsupported_parameters(self):
        import torch
        from opennpu.frontend.canonical import canonicalize_to_graph_ir, UnsupportedGraph
        from opennpu.frontend.torch import import_torch_module

        class Invalid(torch.nn.Module):
            def __init__(self, fn):
                super().__init__()
                self.fn = fn

            def forward(self, x):
                return self.fn(x)

        x = torch.ones((1, 2, 5, 16))
        for fn in (lambda t: t.pow(1.25), lambda t: t / 0.0, lambda t: t.mean((1, 2)),
                   lambda t: t.repeat_interleave(3, dim=-1)):
            with self.assertRaises((ValueError, UnsupportedGraph)):
                canonicalize_to_graph_ir(*import_torch_module(Invalid(fn), (x,)))

    def test_spatial_classifier(self):
        self.compare(classifier, (1, 1, 28, 28), ('direct', 'onnx', 'bridge'))

    def test_pool_and_pointwise(self):
        for factory in (pooled, pointwise, scaled):
            self.compare(factory, (1, 3, 6, 8), ('direct', 'onnx'))

    def test_padded_output_and_live_cuts(self):
        self.compare(spatial, (1, 3, 6, 8), ('direct', 'onnx'))
        for limit in (1, 2):
            self.compare(pointwise, (1, 3, 6, 8), limit=limit)

    def test_order_sensitive_consumer(self):
        import torch
        torch.compiler.reset()
        with tempfile.TemporaryDirectory() as tmp, self.assertRaisesRegex(Diagnostic, 'logical NCHW'):
            compile_model(torch=f'{__file__}:ordered', input_shape='1,3,6,8', torch_route='direct',
                          partition='single', out=Path(tmp) / 'bundle')

    def test_hard_activations(self):
        self.compare(hard_swish, (4, 32))
        self.compare(hard_swish, (2, 4104))
        self.compare(hard_sigmoid, (4, 64), ('direct', 'onnx'))
        self.compare(hard_mlp, (4, 64), scale=0.25)
        self.compare(squeeze_excite, (1, 32, 4, 4), ('direct', 'onnx'))
