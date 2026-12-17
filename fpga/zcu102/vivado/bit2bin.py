"""Convert an unencrypted ZCU102 Vivado .bit to FPGA Manager .bit.bin."""
from argparse import ArgumentParser
from array import array
from hashlib import sha256
from pathlib import Path
import json


def convert(data):
    magic = bytes.fromhex('00090ff00ff00ff00ff0000001')
    if not data.startswith(magic):
        raise ValueError("Invalid Xilinx .bit magic")
    offset = len(magic)
    for key in b'abcde':
        if offset >= len(data) or data[offset] != key:
            raise ValueError("Unexpected .bit field sequence")
        n = 4 if key == ord('e') else 2
        length = int.from_bytes(data[offset+1:offset+1+n], 'big')
        offset += 1 + n
        if length < 1 or offset + length > len(data):
            raise ValueError("Invalid .bit field length")
        payload = data[offset:offset+length]
        if key == ord('b') and payload.rstrip(b'\0') != b'xczu9eg-ffvb1156-2-e':
            raise ValueError("Expected xczu9eg-ffvb1156-2-e")
        offset += length
    if offset != len(data) or length % 4:
        raise ValueError("Unexpected .bit payload alignment or trailing data")
    sync = payload.find(bytes.fromhex('aa995566'))
    if sync < 0 or sync % 4:
        raise ValueError("No aligned Xilinx sync word")
    words = array('I', payload)
    if words.itemsize != 4:
        raise RuntimeError("Need 32-bit unsigned int")
    words.byteswap()
    return words.tobytes(), sync


if __name__ == '__main__':
    ap = ArgumentParser(description=__doc__)
    ap.add_argument('input', type=Path)
    ap.add_argument('output', type=Path)
    args = ap.parse_args()
    blob, position = convert(args.input.read_bytes())
    with args.output.open('xb') as f:
        f.write(blob)
    print(json.dumps(dict(bytes=len(blob), sha256=sha256(blob).hexdigest(),
                          sync_offset=position)))
