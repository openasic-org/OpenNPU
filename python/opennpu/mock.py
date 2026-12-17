"""In-process transport mock for the mock backend, mirroring the C mock's zero outputs."""
import hashlib
import json
from pathlib import Path


class OfflineWorker:
    def __init__(self, command, timeout, *, root):
        self.root = root
        if ('--mock' not in command or '--power' in command
                or command[command.index('--ports') + 1] != '6'):
            raise ValueError('Build the C worker with make -j4 -C runtime chain for this configuration')
        self.stages = {}
        self.outputs = {}

    def request(self, op, *, stage_id, **kw):
        if op == 'load_stage':
            for source in kw['pinned_stages']:
                if source not in self.outputs:
                    raise ValueError('missing live producer')
            task = Path(kw['task_json']).read_bytes()
            image = Path(kw['image_path']).read_bytes()
            digest = hashlib.sha256(image).hexdigest()
            if (hashlib.sha256(task).hexdigest() != kw['expected_task_sha256']
                    or digest != kw['expected_image_sha256']):
                raise ValueError('changed stage bytes')
            self.stages[stage_id] = json.loads(task), bytearray(image)
            return dict(sha256=digest, image_bytes=len(image))
        if op != 'run_stage':
            raise ValueError('unknown mock operation')
        task, image = self.stages[stage_id]
        if kw['tag'] != task['task_tag'] or kw['power']:
            raise ValueError('bad mock request')
        for patch in kw['patches']:
            start, n = patch['offset'], patch['bytes']
            if 'from_stage' in patch:
                offset = patch['from_offset']
                data = self.outputs[patch['from_stage']][offset:offset+n]
            else:
                data = Path(patch['path']).read_bytes()
            if start < 0 or n < 1 or start + n > len(image) or len(data) != n:
                raise ValueError('invalid patch extent')
            image[start:start+n] = data
        size = task['output_bytes']
        if not 0 < size <= len(image) - task['output']:
            raise ValueError('invalid mock output extent')
        out = self.outputs[stage_id] = bytes(size)
        Path(kw['output_path']).write_bytes(out)
        return dict(stage_id=stage_id, mock=True, silicon_qualified=False, n_ports=6,
                    done_tag=kw['tag'], quiescent=True, cycles=0,
                    output_sha256=hashlib.sha256(out).hexdigest())

    def close(self):
        self.stages.clear()
        self.outputs.clear()
