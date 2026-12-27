#!/usr/bin/env python3
"""Stage and atomically install a tested artifact; never restart the NFS service.

Exits 3, with nothing installed, when the NAS has had this sequence or a later one (promote.sh).
The deployment runner supplies NAS access via its existing SSH config/agent.
SecretSpec optionally supplies BARGE_SSH_IDENTITY as a key-file path.
"""
import argparse
import contextlib
import hashlib
import json
import os
import pathlib
import re
import shlex
import subprocess
import sys
import time

SUPERSEDED = 3  # promote.sh's exit code
BACKOFFS = (5, 10, 20, 40, 80)  # 155 s total backoff (> 2 min) across 5 retries.
REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
STAGE_FILES = (
    ('nas/openrc/barge.initd', 'barge.initd'),
    ('nas/openrc/barge.confd', 'barge.confd'),
)


class _ConnectionFailure(Exception):
    """Transient SSH/network connection loss during an install attempt."""

    def __init__(self, step, result, cause=None):
        super().__init__(step)
        self.step = step
        self.result = result
        self.cause = cause

    def format_error(self):
        parts = []
        for proc in (self.cause, self.result):
            if proc is None:
                continue
            msg = (proc.stderr or proc.stdout or '').strip()
            if msg and msg not in parts:
                parts.append(msg)
        return '; '.join(parts) or f'exit {self.result.returncode}'

    def as_called_process_error(self):
        proc = self.cause or self.result
        return subprocess.CalledProcessError(proc.returncode, proc.args, output=proc.stdout, stderr=proc.stderr)


def verify(binary, metadata, sha):
    if not re.fullmatch(r'[0-9a-f]{40}', sha): raise ValueError('full commit SHA required')
    if metadata['sha'] != sha or metadata['zig'] != '0.17.1' or metadata['target'] != 'arm-linux-musleabi' or metadata['cpu'] != 'generic+v7a':
        raise ValueError('artifact provenance mismatch')
    if hashlib.sha256(binary.read_bytes()).hexdigest() != metadata['sha256']:
        raise ValueError('artifact checksum mismatch')


def _support_path(relative):
    local = pathlib.Path(relative)
    return local if local.exists() else REPO_ROOT / relative


def _build_ssh_commands(identity=None):
    opts = ['-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes', '-o', 'ConnectTimeout=10']
    ssh = ['ssh', *opts]
    scp = ['scp', '-q', *opts]
    if identity:
        ssh += ['-i', identity]
        scp += ['-i', identity]
    return ssh, scp


def _emit_output(proc):
    if proc.stdout:
        sys.stdout.write(proc.stdout)
        sys.stdout.flush()
    if proc.stderr:
        sys.stderr.write(proc.stderr)
        sys.stderr.flush()


def _run_ssh_step(cmd, step, input_text=None):
    res = subprocess.run(cmd, input=input_text, capture_output=True, text=True)
    if res.returncode == 255:
        raise _ConnectionFailure(step, res)
    if res.returncode != 0:
        _emit_output(res)
        raise subprocess.CalledProcessError(res.returncode, res.args, output=res.stdout, stderr=res.stderr)
    return res


@contextlib.contextmanager
def _main_guard(repo, sha):
    """Hold a verify-only Git transaction from the last head check through publication."""
    if repo is None:
        yield
        return
    git = ['git', f'--git-dir={repo}']
    with subprocess.Popen(git + ['update-ref', '--stdin'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as tx:
        tx.stdin.write(f'start\nverify refs/heads/main {sha}\nprepare\n')
        tx.stdin.flush()
        if tx.stdout.readline().strip() != 'start: ok' or tx.stdout.readline().strip() != 'prepare: ok':
            head = subprocess.check_output(git + ['rev-parse', '--verify', 'refs/heads/main'], text=True).strip()
            if head != sha:
                raise subprocess.CalledProcessError(4, git)
            raise RuntimeError('cannot lock main for installation')
        try:
            yield
        finally:
            tx.stdin.write('abort\n')
            tx.stdin.flush()
            tx.stdout.readline()


def _run_attempt(host, binary, sha, sequence, meta, ssh, scp, promote_script, main_repo):
    _run_ssh_step(ssh + [host, 'true'], 'ssh probe')
    # mktemp and the remote flock cover separate workflow processes and interrupted uploads.
    staging = _run_ssh_step(ssh + [host, 'mktemp -d /usr/local/bin/.barge-stage.XXXXXX'], 'mktemp').stdout.strip()
    if not re.fullmatch(r'/usr/local/bin/\.barge-stage\.[A-Za-z0-9]+', staging):
        raise RuntimeError('invalid remote staging directory')
    try:
        files = [(binary, 'barge'), (binary.with_suffix('.json'), 'barge.json')] + [
            (_support_path(src), name) for src, name in STAGE_FILES
        ]
        for source, name in files:
            res = subprocess.run(scp + [str(source), f'{host}:{staging}/{name}'], capture_output=True, text=True)
            if res.returncode != 0:
                probe = subprocess.run(ssh + [host, 'true'], capture_output=True, text=True)
                if probe.returncode == 255:
                    raise _ConnectionFailure(f'scp {name}', probe, cause=res)
                _emit_output(res)
                raise subprocess.CalledProcessError(res.returncode, res.args, output=res.stdout, stderr=res.stderr)
        with _main_guard(main_repo, sha):
            promote = _run_ssh_step(
                ssh + [host, 'sh', '-s', '--', staging, str(sequence), sha, meta['sha256']],
                'promote.sh',
                input_text=promote_script,
            )
        _emit_output(promote)
    finally:
        subprocess.run(ssh + [host, 'rm -rf -- ' + shlex.quote(staging)], capture_output=True, text=True, check=False)


def deploy(host, binary, sha, sequence, identity=None, backoffs=BACKOFFS, sleep=None, main_repo=None):
    """Verify artifact provenance and install onto the NAS, retrying transient SSH drops."""
    if sequence < 1:
        raise ValueError('positive monotonic sequence required')
    meta = json.loads(binary.with_suffix('.json').read_text())
    verify(binary, meta, sha)
    ssh, scp = _build_ssh_commands(identity)
    promote_script = _support_path('nas/openrc/promote.sh').read_text()
    sleep_fn = time.sleep if sleep is None else sleep
    max_attempts = len(backoffs) + 1
    for attempt in range(1, max_attempts + 1):
        print(f'deploy attempt {attempt}/{max_attempts}: connecting to {host}', file=sys.stderr, flush=True)
        try:
            _run_attempt(host, binary, sha, sequence, meta, ssh, scp, promote_script, main_repo)
            if attempt > 1:
                print(f'deploy attempt {attempt}/{max_attempts}: succeeded', file=sys.stderr, flush=True)
            return
        except _ConnectionFailure as err:
            detail = err.format_error()
            if attempt == max_attempts:
                print(f'deploy attempt {attempt}/{max_attempts} failed ({err.step}): {detail}; giving up',
                      file=sys.stderr, flush=True)
                raise err.as_called_process_error()
            delay = backoffs[attempt - 1]
            print(f'deploy attempt {attempt}/{max_attempts} failed ({err.step}): {detail}; retrying in {delay}s',
                  file=sys.stderr, flush=True)
            sleep_fn(delay)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--host', default='nas-root')
    ap.add_argument('--binary', type=pathlib.Path, default=pathlib.Path('nas/bin/barge'))
    ap.add_argument('--main-repo')
    ap.add_argument('--sha', required=True)
    ap.add_argument('--sequence', type=int, required=True)
    args = ap.parse_args()
    if args.sequence < 1: ap.error('positive monotonic sequence required')
    try:
        deploy(args.host, args.binary, args.sha, args.sequence,
               identity=os.environ.get('BARGE_SSH_IDENTITY'), main_repo=args.main_repo)
    except subprocess.CalledProcessError as err:
        if err.returncode in (SUPERSEDED, 4): sys.exit(err.returncode)
        raise


if __name__ == '__main__': main()
