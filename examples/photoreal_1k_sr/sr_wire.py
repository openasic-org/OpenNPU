"""NumPy DDR tensor packing and unpacking helpers for OpenNPU tiled SR bundles."""
from __future__ import annotations

import math
from typing import Any

import numpy as np

BF16_CONV_CHUNK_ELEMS = 1048576


def _req_int(val: Any, name: str, *, min_val: int | None = None, max_val: int | None = None) -> int:
    if not isinstance(val, int) or isinstance(val, bool):
        raise ValueError(f'Metadata field {name!r} must be an exact int, got {type(val).__name__}: {val!r}')
    if min_val is not None and val < min_val:
        raise ValueError(f'Metadata field {name!r}={val} < {min_val}')
    if max_val is not None and val > max_val:
        raise ValueError(f'Metadata field {name!r}={val} > {max_val}')
    return val


def _req_int_list(val: Any, name: str, *, non_empty: bool = True, min_val: int = 0) -> list[int]:
    if not isinstance(val, list) or (non_empty and len(val) == 0):
        raise ValueError(f'Metadata field {name!r} must be a non-empty list[int], got {val!r}')
    return [_req_int(x, f'{name}[{i}]', min_val=min_val) for i, x in enumerate(val)]


def fp32_to_bf16_u16(arr: np.ndarray) -> np.ndarray:
    """Bounded-workspace IEEE-754 Round-to-Nearest-Even FP32 -> BF16 uint16."""
    f32 = np.ascontiguousarray(arr, dtype='<f4')
    flat = f32.reshape(-1)
    out = np.empty(flat.size, dtype='<u2')
    for s in range(0, flat.size, BF16_CONV_CHUNK_ELEMS):
        e = min(s + BF16_CONV_CHUNK_ELEMS, flat.size)
        u32 = flat[s:e].view('<u4')
        is_nan = (u32 & 0x7FFFFFFF) > 0x7F800000
        lsb = (u32 >> 16) & 1
        rounded = u32 + np.uint32(0x7FFF) + lsb
        bf16 = (rounded >> 16).astype('<u2')
        if np.any(is_nan):
            bf16 = np.where(is_nan, np.uint16(0x7FC0), bf16)
        out[s:e] = bf16
    return out.reshape(f32.shape)


def bf16_u16_to_fp32(raw_bytes: bytes, shape: tuple[int, ...]) -> np.ndarray:
    u16 = np.frombuffer(raw_bytes, dtype='<u2').reshape(shape)
    u32 = u16.astype('<u4') << np.uint32(16)
    return u32.view('<f4').copy()


def _extract_slot_addresses(slot: dict[str, Any]) -> list[int]:
    if 'addresses' in slot:
        return _req_int_list(slot['addresses'], 'slot.addresses', non_empty=True, min_val=0)
    if 'address' in slot:
        return [_req_int(slot['address'], 'slot.address', min_val=0)]
    raise ValueError(f'Slot descriptor missing both addresses and address: {slot}')


def pack_input_for_slot(arr: np.ndarray, logical_shape: list[int], slot: dict[str, Any]) -> bytes:
    """Pack logical FP32 tensor into the exact DDR byte layout of task.json['inputs'][i]['slots'][j]."""
    log_shape = _req_int_list(logical_shape, 'logical_shape', non_empty=True, min_val=1)
    a = np.asarray(arr, dtype=np.float32)
    if not np.isfinite(a).all():
        raise ValueError('Non-finite values in live input tensor')
    if tuple(a.shape) != tuple(log_shape):
        raise ValueError(f'Strict input shape mismatch: got {tuple(a.shape)}, expected logical_shape {tuple(log_shape)}')

    rows = _req_int(slot.get('rows'), 'slot.rows', min_val=1)
    pitch = _req_int(slot.get('pitch'), 'slot.pitch', min_val=1)
    expected_b = _req_int(slot.get('bytes'), 'slot.bytes', min_val=1)
    phys_shape = _req_int_list(slot.get('physical_shape'), 'slot.physical_shape', non_empty=True, min_val=1)
    dtype = slot.get('dtype')
    if dtype not in ('fp32', 'bf16'):
        raise ValueError(f'Unsupported slot dtype: {dtype!r}')
    if len(phys_shape) != 2 or phys_shape[0] != rows:
        raise ValueError(f'Inconsistent slot physical_shape {phys_shape} vs rows={rows}')
    if rows * pitch != expected_b:
        raise ValueError(f'Inconsistent slot extent: rows({rows}) * pitch({pitch}) != bytes({expected_b})')

    layout = slot.get('layout')
    if ((layout == 'rows' and len(log_shape) >= 3 or layout == 'nhwc' and len(log_shape) == 4)
            and math.prod(log_shape[:-1]) == rows):
        mat = a.reshape(rows, log_shape[-1])
    elif layout == 'nct' and len(log_shape) == 3 and log_shape[0] == 1 and log_shape[2] == rows:
        mat = a[0].T
    elif layout not in (None, 'nchw'):
        raise ValueError(f'Invalid input layout {layout} for {log_shape}')
    elif len(log_shape) == 4:
        if log_shape[0] != 1 or phys_shape[0] != log_shape[2] * log_shape[3]:
            raise ValueError(f'Unsupported 4D input layout: logical={log_shape} physical={phys_shape}')
        _, c, h, w = log_shape
        mat = np.transpose(a, (0, 2, 3, 1)).reshape(h * w, c)
    elif len(log_shape) == 3:
        if log_shape[0] != 1 or log_shape[1] != rows:
            raise ValueError(f'Unsupported 3D input layout: logical={log_shape} rows={rows}')
        mat = a.reshape(rows, log_shape[2])
    elif len(log_shape) == 2:
        if log_shape[0] != rows:
            raise ValueError(f'Unsupported 2D input layout: logical={log_shape} rows={rows}')
        mat = a
    else:
        raise ValueError(f'Unsupported logical_shape rank {len(log_shape)}: {log_shape}')

    if mat.shape[0] != rows:
        raise ValueError(f'Packed row count {mat.shape[0]} != slot rows {rows}')

    phys_cols = phys_shape[1]
    if mat.shape[1] < phys_cols:
        mat = np.pad(mat, ((0, 0), (0, phys_cols - mat.shape[1])), mode='constant', constant_values=0.0)
    elif mat.shape[1] != phys_cols:
        raise ValueError(f'Input shape mismatch: mat={mat.shape} vs phys_cols={phys_cols} (slot={slot})')

    if dtype == 'fp32':
        raw_mat = np.ascontiguousarray(mat, dtype='<f4')
        row_b = phys_cols * 4
    else:
        raw_mat = fp32_to_bf16_u16(mat)
        row_b = phys_cols * 2

    raw_bytes_rows = raw_mat.tobytes()
    if pitch == row_b:
        out = raw_bytes_rows
    elif pitch > row_b:
        pad = bytes(pitch - row_b)
        out = b''.join(raw_bytes_rows[r * row_b:(r + 1) * row_b] + pad for r in range(rows))
    else:
        raise ValueError(f'pitch {pitch} < row_b {row_b}')

    if len(out) != expected_b:
        raise ValueError(f'Packed input size {len(out)} != slot bytes {expected_b}')
    return out


def unpack_output_bytes(raw_bytes: bytes, task: dict[str, Any]) -> np.ndarray:
    """Unpack hardware output DDR bytes back into logical FP32 numpy tensor with strict validation."""
    expected_bytes = _req_int(task.get('output_bytes'), 'output_bytes', min_val=1)
    if len(raw_bytes) != expected_bytes:
        raise ValueError(f'Output byte length mismatch: got {len(raw_bytes)}, expected {expected_bytes}')
    dtype = task.get('output_dtype')
    if dtype == 'u32':
        logical = _req_int_list(task.get('logical_output_shape'), 'logical_output_shape', non_empty=True, min_val=1)
        rows = math.prod(logical)
        if task.get('physical_output_shape') != [rows, 4] or len(raw_bytes) != rows * 16:
            raise ValueError('Invalid row index output layout')
        return np.frombuffer(raw_bytes, dtype='<u4').reshape(rows, 4)[:, 0].astype(np.int64).reshape(logical)
    if dtype not in ('fp32', 'bf16'):
        raise ValueError(f'Unsupported output_dtype: {dtype!r}')
    log_shape = _req_int_list(task.get('logical_output_shape'), 'logical_output_shape', non_empty=True, min_val=1)
    phys_shape = _req_int_list(task.get('physical_output_shape'), 'physical_output_shape', non_empty=True, min_val=1)

    if dtype == 'fp32':
        phys = np.frombuffer(raw_bytes, dtype='<f4').reshape(phys_shape).copy()
    else:
        phys = bf16_u16_to_fp32(raw_bytes, tuple(phys_shape))

    if len(phys_shape) != 2:
        raise ValueError(f'Unsupported non-2D physical_output_shape: {phys_shape} (logical={log_shape})')
    if task.get('output_layout') == 'column':
        if (len(log_shape) > 3 or 'spatial_output_shape' in task
                or math.prod(log_shape) != phys_shape[0]):
            raise ValueError(f'Invalid reduced column layout {log_shape} for {phys_shape}')
        out = np.ascontiguousarray(phys[:, 0].reshape(log_shape), dtype=np.float32)
    elif 'output_layout' in task:
        if (task['output_layout'] != 'rows' or len(log_shape) < 3 or 'spatial_output_shape' in task
                or math.prod(log_shape[:-1]) != phys_shape[0] or log_shape[-1] > phys_shape[1]):
            raise ValueError(f'Invalid row-major output layout {log_shape} for {phys_shape}')
        out = np.ascontiguousarray(phys[:, :log_shape[-1]].reshape(log_shape), dtype=np.float32)
    elif 'spatial_output_shape' in task or len(log_shape) == 4:
        spatial = _req_int_list(task.get('spatial_output_shape', log_shape),
                                'spatial_output_shape', non_empty=True, min_val=1)
        if (len(spatial) != 4 or spatial[0] != 1 or phys_shape[0] != spatial[2] * spatial[3]
                or phys_shape[1] < spatial[1] or math.prod(spatial) != math.prod(log_shape)
                or ('spatial_output_shape' in task and not
                    (len(log_shape) == 2 or (len(log_shape) == 3 and log_shape[0] == 1)))):
            raise ValueError(f'Invalid spatial output layout: {spatial} -> {log_shape}, physical={phys_shape}')
        _, c, h, w = spatial
        nhwc = phys[:, :c].reshape(1, h, w, c)
        out = np.ascontiguousarray(nhwc.transpose(0, 3, 1, 2), dtype=np.float32).reshape(log_shape)
    elif len(log_shape) == 3:
        if log_shape[0] != 1 or phys_shape[0] != log_shape[1] or phys_shape[1] < log_shape[2]:
            raise ValueError(f'Invalid 3D output layout: logical={log_shape} physical={phys_shape}')
        out = np.ascontiguousarray(phys[:, :log_shape[2]].reshape(log_shape), dtype=np.float32)
    elif len(log_shape) == 2:
        if phys_shape[0] != log_shape[0] or phys_shape[1] < log_shape[1]:
            raise ValueError(f'Invalid 2D output layout: logical={log_shape} physical={phys_shape}')
        out = np.ascontiguousarray(phys[:, :log_shape[1]], dtype=np.float32)
    else:
        raise ValueError(f'Unsupported logical_output_shape rank {len(log_shape)}: {log_shape}')

    if not np.isfinite(out).all():
        raise RuntimeError('Non-finite values detected in unpacked hardware output tensor')
    return out
