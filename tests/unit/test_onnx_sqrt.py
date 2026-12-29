"""Check Sqrt fusion against the original ONNX graph, including shared results."""
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

import numpy as np

from opennpu import compile_model
from opennpu.bundle import output_stages, unpack

HAS_ONNX = importlib.util.find_spec("onnx") is not None
if HAS_ONNX:
    import onnx
    from onnx import TensorProto, helper
    from onnx.reference import ReferenceEvaluator


@unittest.skipUnless(HAS_ONNX, "onnx not installed")
class SqrtFusionTests(unittest.TestCase):
    def check_graph(self, nodes, outputs):
        # Powers of four give exact roots and reciprocals in both references.
        x = np.tile(np.array([1, 4, 16, 64], dtype=np.float32), (1, 4))
        sqrt = helper.make_node("Sqrt", ["x"], ["s"])
        graph = helper.make_graph(
            [sqrt, *nodes], "shared_sqrt",
            [helper.make_tensor_value_info("x", TensorProto.FLOAT, x.shape)],
            [helper.make_tensor_value_info(name, TensorProto.FLOAT, x.shape) for name in outputs],
        )
        model = helper.make_model(graph, opset_imports=[helper.make_opsetid("", 17)])
        expected = ReferenceEvaluator(model).run(None, {"x": x})
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            onnx.save(model, root / "model.onnx")
            np.save(root / "x.npy", x)
            bundle = root / "bundle"
            doc = compile_model(onnx=root / "model.onnx", inputs=root / "x.npy",
                                out=bundle, quant="int8")
            for stage_id, ref in zip(output_stages(doc), expected, strict=True):
                stage = bundle / "stages" / stage_id
                task = json.loads((stage / "task.json").read_text(encoding="utf-8"))
                actual = unpack((stage / "expected.bin").read_bytes(), task)
                np.testing.assert_array_equal(actual, ref)
            return [op for binding in doc["bindings"] for op in binding["ops"]]

    def test_single_use_fuses(self):
        ops = self.check_graph([helper.make_node("Reciprocal", ["s"], ["r"])], ["r"])
        self.assertEqual(ops, ["rsqrt"])

    def test_shared_by_add(self):
        self.check_graph([
            helper.make_node("Reciprocal", ["s"], ["r"]),
            helper.make_node("Add", ["s", "r"], ["y"]),
        ], ["y"])

    def test_exported_sqrt(self):
        self.check_graph([helper.make_node("Reciprocal", ["s"], ["r"])], ["s", "r"])

    def test_exported_alias_with_unit_numerator(self):
        self.check_graph([
            helper.make_node("Identity", ["s"], ["alias"]),
            helper.make_node("Constant", [], ["one"], value_float=1.0),
            helper.make_node("Div", ["one", "alias"], ["r"]),
        ], ["r", "alias"])

    def test_shared_through_identity(self):
        for op, inputs in (("Reciprocal", ["alias"]), ("Div", ["x", "alias"])):
            with self.subTest(op=op):
                self.check_graph([
                    helper.make_node("Identity", ["s"], ["alias"]),
                    helper.make_node(op, inputs, ["r"]),
                    helper.make_node("Add", ["alias", "r"], ["y"]),
                ], ["y"])
