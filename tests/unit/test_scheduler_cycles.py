"""Shell-cycle reporting for scheduled v1 matrix commands."""
from dataclasses import replace
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from opennpu.isa.contract import encode_v9_op2_morph_flags
from opennpu.isa.profile import COMPAT_PROFILE
from opennpu.scheduler.engine_graph import Engine, TileCommand
from opennpu.scheduler.engine_scheduler import estimate_command_cycles


def projection(m, n, k, *, mode=0, group=64, int8=False, w4=False, fold=False):
    flags = encode_v9_op2_morph_flags(4, morph_mode=mode, is_int8=int8, is_w4=w4,
                                      k_group=group, gemv_m1_fold=fold)
    return TileCommand('projection', Engine.PE, (2, flags, m | (n << 16), k, 0, 0, 0, 4 * n))


def service(cmd, **kwargs):
    return estimate_command_cycles(cmd, model_pe_service=True, **kwargs)


class SchedulerCycleTests(unittest.TestCase):
    def test_shell_clock_and_loader_bottleneck(self):
        # v1 RTL, isolated OP2, launch handshake to completion handshake in
        # shell clocks. The same matrix can be limited by very different paths.
        for cmd, measured in (
            (projection(16, 128, 512), 2323),
            (projection(16, 128, 512, int8=True), 1211),
            (projection(4, 128, 512, mode=1), 2175),
            (projection(4, 128, 512, mode=1, int8=True), 1146),
            (projection(16, 128, 512, w4=True, group=32), 2895),
            (projection(4, 128, 32, mode=2, w4=True, group=32), 516),
        ):
            with self.subTest(cmd=cmd.payload):
                self.assertLess(abs(service(cmd) - measured), measured * 0.15)

    def test_partial_tiles_stripes_and_alignment(self):
        # Wide-N mode needs another pass at M=5. A final short tile
        # still reads the full weight panel.
        self.assertGreater(service(projection(5, 128, 512, mode=1)),
                           service(projection(4, 128, 512, mode=1)))
        self.assertEqual(service(projection(16, 128, 96, int8=True, group=64)),
                         service(projection(16, 128, 96, int8=True, group=32)))
        # K=528 misaligns every odd BF16 activation row.
        self.assertGreater(service(projection(16, 16, 528)), service(projection(16, 16, 544)))
        # Full and partial W4 tiles have different activation loader demands.
        self.assertLess(service(projection(17, 128, 256, group=32, w4=True)),
                        service(projection(32, 128, 256, group=32, w4=True)))

    def test_search_fold_and_older_profiles_keep_their_costs(self):
        cmd = projection(16, 128, 512)
        self.assertEqual(estimate_command_cycles(cmd), 12 + 8 * (512 + 6))
        self.assertEqual(service(cmd, hw_profile=COMPAT_PROFILE), service(cmd))
        for profile in ('baseline', 'matrix', 'stream'):
            self.assertEqual(service(cmd, hw_profile=profile), estimate_command_cycles(cmd, hw_profile=profile))
        for fold in (True, False):
            single = projection(1, 64, 256, mode=1, group=32, w4=True, fold=fold)
            self.assertEqual(service(single), estimate_command_cycles(single))
        legacy = replace(cmd, payload=(2, 4, *cmd.payload[2:]))
        self.assertEqual(service(legacy), estimate_command_cycles(legacy))

    @unittest.skipUnless(importlib.util.find_spec('onnx'), 'onnx not installed')
    def test_report_only_changes_metadata(self):
        import numpy as np
        import onnx
        from onnx import TensorProto, helper, numpy_helper
        from opennpu import compile_model, verify_bundle

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            x = helper.make_tensor_value_info('x', TensorProto.FLOAT, [16, 128])
            y = helper.make_tensor_value_info('y', TensorProto.FLOAT, [16, 64])
            w = numpy_helper.from_array(np.eye(128, 64, dtype=np.float32), 'w')
            node = helper.make_node('MatMul', ['x', 'w'], ['y'])
            graph = helper.make_graph([node], 'projection', [x], [y], [w])
            model = helper.make_model(graph, opset_imports=[helper.make_opsetid('', 17)], ir_version=9)
            onnx.save(model, root / 'model.onnx')
            np.save(root / 'input.npy', np.ones((16, 128), dtype=np.float32))

            def build(name):
                bundle = root / name
                doc = compile_model(onnx=root / 'model.onnx', inputs=root / 'input.npy',
                                    quant='int8', out=bundle, partition='single')
                self.assertTrue(verify_bundle(bundle, strict=True)['verified'])
                path = (bundle / doc['stages'][0]).parent
                matrix = json.loads((path / 'schedule.json').read_text())['matrix']
                return matrix, (path / 'image.bin').read_bytes(), (path / 'expected.bin').read_bytes()

            def search_cost(cmd, *, hw_profile, **kwargs):
                return estimate_command_cycles(cmd, hw_profile=hw_profile)

            with patch('opennpu.lowering.compiler.estimate_command_cycles', search_cost):
                previous, image, expected = build('previous')
            current, new_image, new_expected = build('current')
            self.assertEqual((image, expected), (new_image, new_expected))
            self.assertEqual(current['scheduler'], previous['scheduler'])
            self.assertNotEqual(current['engine_cycle_totals']['PE'], previous['engine_cycle_totals']['PE'])
            costs = current['engine_cycle_totals'].values()
            self.assertLessEqual(max(costs), current['final_model_cycles'])
            self.assertLessEqual(current['final_model_cycles'], sum(costs))
