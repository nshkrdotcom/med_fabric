#!/usr/bin/env python3
"""Bind a successful leaf to concrete mandatory proof and retained file bytes."""
import hashlib
import json
import os
from pathlib import Path
import sys


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as source:
        for block in iter(lambda: source.read(1024 * 1024), b''):
            value.update(block)
    return value.hexdigest()


def write_result(matrix, gate, attempt, output):
    attempt = Path(attempt).absolute()
    declaration = json.loads(Path(matrix).read_text())['qualification_gates']['gates'][gate]
    required = declaration['required_leaf_outputs']
    if not required or len(required) != len(set(required)):
        raise ValueError('Missing or repeated mandatory leaf proof')
    outputs = {}

    def record(path, expected=None):
        path = Path(path)
        if not path.is_absolute() or not path.is_relative_to(attempt):
            raise ValueError('Proof path escaped the owned attempt')
        if path.resolve() != path or not path.is_file() or path.is_symlink():
            raise ValueError('Proof must be a regular file without link ancestors: '+str(path))
        value = digest(path)
        if expected is not None and value != expected:
            raise ValueError('Proof checksum changed: '+str(path))
        outputs[str(path)] = value

    for relative in required:
        path = attempt / relative
        if Path(relative).is_absolute() or '..' in Path(relative).parts:
            raise ValueError('Invalid mandatory proof path')
        record(path)
    if (attempt / 'exit-status').read_text().strip() != '0':
        raise ValueError('Leaf command did not succeed')
    if gate.startswith('fabric-source-'):
        value = json.loads((attempt / 'source.json').read_text())
        context, app = gate.removeprefix('fabric-source-').rsplit('-', 1)
        expected_context = 'default' if context == 'default' else 'selected'
        if (value['schema'], value['status'], value['context'], value['applications']) != (
                'medfabric.source_lane.v1', 'passed', expected_context, [app]):
            raise ValueError('Wrong source lane proof')
        if not value['locks'] or set(value['locks']) != set(value['lock_files']):
            raise ValueError('Source lane omitted genuine lock files')
        for name, checksum in value['locks'].items():
            record(Path(value['lock_files'][name]), checksum)
    if 'source-context-proof.json' in required:
        value = json.loads((attempt / 'source-context-proof.json').read_text())
        if value['schema'] != 'medfabric.focused_source.v1' or value['status'] != 'passed':
            raise ValueError('Invalid selected source proof')
        if not value['inputs']:
            raise ValueError('Source proof omitted active inputs')
        for name, checksum in value['inputs'].items():
            record(Path(name), checksum)
    if gate == 'fabric-projects':
        value = json.loads((attempt / 'locks/inputs.json').read_text())
        if not value:
            raise ValueError('Full source quality omitted actual locks')
        for entry in value.values():
            record(Path(entry['file']), entry['sha256'])
    omitted = {'deps', '_build', 'node_modules', 'source-cache', 'source-context',
               'registry', 'consumers', 'release', 'releases', 'pgdata'}
    for path in attempt.rglob('*'):
        if any(part in omitted for part in path.relative_to(attempt).parts):
            continue
        if path.is_symlink():
            raise ValueError('Unexpected link in retained leaf proof: '+str(path))
        if path.is_file():
            record(path)
    report = {'schema':'medfabric.qualification_leaf.v1', 'gate':gate, 'status':'passed',
              'cleanup':'complete', 'attempt':str(attempt), 'outputs':outputs}
    temporary = Path(str(output)+'.new')
    with temporary.open('x') as destination:
        json.dump(report, destination, sort_keys=True)
        destination.write('\n'); destination.flush(); os.fsync(destination.fileno())
    temporary.replace(output)


if __name__ == '__main__':
    if len(sys.argv) != 5:
        raise SystemExit('Usage: qualification_outputs.py MATRIX GATE ATTEMPT RESULT')
    write_result(*sys.argv[1:])
