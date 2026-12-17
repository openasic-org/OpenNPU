"""Fixed-seed architecture fragments for onboarding, deliberately independent of checkpoint files."""

import numpy as np


def export(name, directory):
    import onnx
    from onnx import TensorProto, helper, numpy_helper

    rng = np.random.default_rng(42)
    weights, nodes = [], []

    def op(kind, output, *args, **attrs):
        nodes.append(helper.make_node(kind, list(args), [output], name=output, **attrs))
        return output

    def weight(key, *dims):
        value = rng.integers(-4, 5, dims).astype(np.float32) / 32
        weights.append(numpy_helper.from_array(value, key))
        return key

    if name in ('resnet18', 'resnet50', 'mobilenetv2'):
        shape = [1, 32, 8, 8]

        def conv(x, key, cin=32, cout=32, k=3, groups=1):
            return op("Conv", key, x, weight(key + "_w", cout, cin // groups, k, k),
                      weight(key + "_b", cout),
                      kernel_shape=[k, k], pads=[k // 2] * 4, group=groups)

        if name == 'resnet18':
            h = op("Relu", "relu1", conv("x", "conv1"))
            residual = conv(h, "conv2")
        else:
            mobile = name == 'mobilenetv2'
            inner = 64 if mobile else 8
            if mobile:
                for value in (0, 6):
                    weights.append(numpy_helper.from_array(np.array(value, np.float32), "limit" + str(value)))

            def activation(key, x):
                if mobile:
                    return op("Clip", key, x, "limit0", "limit6")
                return op("Relu", key, x)

            h = activation("relu1", conv("x", "conv1", 32, inner, 1))
            h = activation("relu2", conv(h, "conv2", inner, inner, groups=inner if mobile else 1))
            residual = conv(h, "conv3", inner, 32, 1)
        if name == 'mobilenetv2':
            op("Add", "out", residual, "x")
        else:
            op("Relu", "out", op("Add", "skip", residual, "x"))
    else:
        shape = [1, 16, 32]
        hidden = op("MatMul", "up", "x", weight("up_w", 32, 64))
        if name in ('qwen3_0p6b_w4', 'qwen3_1p7b_w4', 'smolvlm2_256m', 'gated_deltanet_340m', 'visage_image'):
            gate = op("MatMul", "gate", "x", weight("gate_w", 32, 64))
            act = op("Mul", "gated", hidden, op("Mul", "silu", gate, op("Sigmoid", "sigmoid", gate)))
        elif name == 'mamba2_370m':
            act = op("Mul", "silu", hidden, op("Sigmoid", "sigmoid", hidden))
        else:
            act = op("Gelu", "gelu", hidden)
        op("Add", "out", "x", op("MatMul", "down", act, weight("down_w", 64, 32)))

    def tensor(key):
        return helper.make_tensor_value_info(key, TensorProto.FLOAT, shape)

    graph = helper.make_graph(nodes, "fragment_" + name, [tensor("x")], [tensor("out")], weights)
    model = helper.make_model(graph, opset_imports=[helper.make_opsetid("", 20)], ir_version=9)
    onnx.checker.check_model(model)
    path = directory / (name + "_fragment.onnx")
    onnx.save(model, path)
    return {"onnx": str(path), "quant": "bf16"}
