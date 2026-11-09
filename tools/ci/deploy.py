#!/usr/bin/env python3
"""Stage and atomically install a tested artifact; never restart the NFS service.

The deployment runner supplies NAS access via its existing SSH config/agent.
SecretSpec optionally supplies BARGE_SSH_IDENTITY as a key-file path.
"""
import argparse
import hashlib
import json
import os
import pathlib
import re
import shlex
import subprocess


def verify(binary, metadata, sha):
    if not re.fullmatch(r'[0-9a-f]{40}', sha): raise ValueError('full commit SHA required')
    if metadata['sha'] != sha or metadata['zig'] != '0.17.1' or metadata['target'] != 'arm-linux-musleabi' or metadata['cpu'] != 'generic+v7a':
        raise ValueError('artifact provenance mismatch')
    if hashlib.sha256(binary.read_bytes()).hexdigest() != metadata['sha256']:
        raise ValueError('artifact checksum mismatch')


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--host', default='nas-root')
    ap.add_argument('--binary', type=pathlib.Path, default=pathlib.Path('nas/bin/barge'))
    ap.add_argument('--sha', required=True)
    ap.add_argument('--sequence', type=int, required=True)
    args = ap.parse_args()
    if args.sequence < 1: ap.error('positive monotonic sequence required')
    meta = json.loads(args.binary.with_suffix('.json').read_text())
    verify(args.binary, meta, args.sha)
    ssh = ['ssh', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes']
    scp = ['scp', '-q', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes']
    identity = os.environ.get('BARGE_SSH_IDENTITY')
    if identity: ssh += ['-i', identity]; scp += ['-i', identity]
    # mktemp and the remote flock cover separate workflow processes and interrupted uploads.
    staging = subprocess.check_output(ssh+[args.host, 'mktemp -d /usr/local/bin/.barge-stage.XXXXXX'], text=True).strip()
    if not re.fullmatch(r'/usr/local/bin/\.barge-stage\.[A-Za-z0-9]+', staging):
        raise RuntimeError('invalid remote staging directory')
    try:
        for source, name in [(args.binary, 'barge'), (args.binary.with_suffix('.json'), 'barge.json'),
                             (pathlib.Path('nas/openrc/barge.initd'), 'barge.initd'),
                             (pathlib.Path('nas/openrc/barge.confd'), 'barge.confd')]:
            subprocess.run(scp+[str(source), f'{args.host}:{staging}/{name}'], check=True)
        subprocess.run(ssh+[args.host, 'sh', '-s', '--', staging, str(args.sequence), args.sha, meta['sha256']],
                       input=pathlib.Path('nas/openrc/promote.sh').read_text(), text=True, check=True)
    finally:
        subprocess.run(ssh+[args.host, 'rm -rf -- '+shlex.quote(staging)], check=False)


if __name__ == '__main__': main()
