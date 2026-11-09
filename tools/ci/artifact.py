#!/usr/bin/env python3
"""Bind the ARM artifact to its tested source and pinned compiler."""
import hashlib
import json
import pathlib
import subprocess
import sys

if __name__ == '__main__':
    binary = pathlib.Path(sys.argv[1])
    compiler = subprocess.check_output(['zig', 'version'], text=True).strip()
    if compiler != '0.17.1': raise SystemExit('Zig 0.17.1 required')
    metadata = {'sha': sys.argv[2], 'sha256': hashlib.sha256(binary.read_bytes()).hexdigest(),
                'target': 'arm-linux-musleabi', 'cpu': 'generic+v7a', 'zig': compiler}
    binary.with_suffix('.json').write_text(json.dumps(metadata, indent=2)+'\n')
