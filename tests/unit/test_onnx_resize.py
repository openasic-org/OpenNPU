"""Check ONNX nearest Resize against the source sampling policy."""
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

import numpy as np

from opennpu import api
from opennpu.bundle import unpack
from opennpu.frontend.ops import Diagnostic


@unittest.skipUnless(importlib.util.find_spec("onnx"), "onnx not installed")
class NearestResizeTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.x = np.arange(64, dtype=np.float32).reshape(1, 16, 2, 2)
        np.save(self.root / "input.npy", self.x)

    def model(self, scales=(1, 1, 2, 2), *, sizes=None, **attrs):
        from onnx import TensorProto, helper, numpy_helper

        if sizes is None:
            inputs = ["x", "", "scales"]
            param = numpy_helper.from_array(np.array(scales, dtype=np.float32), "scales")
        else:
            inputs = ["x", "", "", "sizes"]
            param = numpy_helper.from_array(np.array(sizes, dtype=np.int64), "sizes")
        node = helper.make_node("Resize", inputs, ["y"], **attrs)
        x = helper.make_tensor_value_info("x", TensorProto.FLOAT, self.x.shape)
        y = helper.make_tensor_value_info("y", TensorProto.FLOAT, [None] * 4)
        graph = helper.make_graph([node], "resize", [x], [y], [param])
        return helper.make_model(graph, opset_imports=[helper.make_opsetid("", 18)])

    def compile_output(self, model):
        import onnx

        onnx.save(model, self.root / "test.onnx")
        with tempfile.TemporaryDirectory(dir=self.root) as out:
            doc = api.compile_model(onnx=self.root / "test.onnx", inputs=self.root / "input.npy",
                                    quant="int8", out=out)
            task = Path(out) / doc["stages"][-1]
            return unpack(task.with_name("expected.bin").read_bytes(), json.loads(task.read_text()))

    def test_integer_repeats_match_onnx(self):
        from onnx.reference import ReferenceEvaluator

        for params in (
            {},
            dict(scales=(1, 1, 1, 1), nearest_mode="floor"),
            dict(scales=(1, 1, 2, 3), coordinate_transformation_mode="asymmetric", nearest_mode="floor"),
            dict(coordinate_transformation_mode="asymmetric", nearest_mode="round_prefer_floor"),
            dict(sizes=(1, 16, 4, 6), coordinate_transformation_mode="pytorch_half_pixel",
                 nearest_mode="round_prefer_ceil"),
            dict(sizes=(4, 6), axes=[2, 3]),
        ):
            with self.subTest(**params):
                model = self.model(**params)
                expected, = ReferenceEvaluator(model).run(None, {"x": self.x})
                np.testing.assert_array_equal(self.compile_output(model), expected)

    def test_ceil_and_floor_choose_different_pixels(self):
        from onnx.reference import ReferenceEvaluator

        model = self.model(coordinate_transformation_mode="asymmetric", nearest_mode="ceil")
        expected, = ReferenceEvaluator(model).run(None, {"x": self.x})
        np.testing.assert_array_equal(expected[0, 0, 0], [0, 1, 1, 1])
        with self.assertRaisesRegex(Diagnostic, "ceil"):
            self.compile_output(model)

    def test_unsupported_policies_and_geometry(self):
        for params in (
            dict(nearest_mode="floor"),  # default half_pixel shifts the pixel boundary
            dict(scales=(1, 1, 3, 3), coordinate_transformation_mode="asymmetric"),
            dict(scales=(1, 1, 2, 3), coordinate_transformation_mode="align_corners"),
            dict(scales=(1, 1, 2, 2.25), coordinate_transformation_mode="asymmetric", nearest_mode="floor"),
            dict(scales=(1, 2, 2, 2)),
            dict(sizes=(1, 16, 3, 4)),
            dict(sizes=(32, 4), axes=[1, 2]),
        ):
            with self.subTest(**params), self.assertRaisesRegex(Diagnostic, "Resize"):
                self.compile_output(self.model(**params))
