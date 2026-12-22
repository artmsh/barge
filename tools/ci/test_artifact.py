import contextlib
import hashlib
import io
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import deploy
from deploy import verify


class ArtifactTests(unittest.TestCase):
    def test_wrong_sha_checksum_toolchain_or_target_never_deploys(self):
        with tempfile.TemporaryDirectory() as d:
            binary = pathlib.Path(d)/'barge'; binary.write_bytes(b'artifact')
            sha = 'a'*40
            metadata = {'sha': sha, 'sha256': hashlib.sha256(b'artifact').hexdigest(),
                        'zig': '0.17.1', 'cpu': 'generic+v7a', 'target': 'arm-linux-musleabi'}
            verify(binary, metadata, sha)
            for field in metadata:
                broken = dict(metadata, **{field: 'wrong'})
                with self.assertRaises(ValueError): verify(binary, broken, sha)
            binary.write_bytes(b'interrupted upload')
            with self.assertRaises(ValueError): verify(binary, metadata, sha)


class PromotionTests(unittest.TestCase):
    @unittest.skipUnless(__import__('shutil').which('flock') and __import__('shutil').which('sha256sum'), 'Linux installer integration runs on the NAS test host')
    def test_atomic_release_rejects_bad_upload_and_stale_run(self):
        import os
        import subprocess
        with tempfile.TemporaryDirectory() as d:
            root = pathlib.Path(d)
            binary_dir = root/'usr/local/bin'; binary_dir.mkdir(parents=True)
            init = root/'etc/init.d'; init.mkdir(parents=True)
            (binary_dir/'barge').write_bytes(b'old executable')
            (init/'barge').write_bytes(b'old service')
            config = root/'etc/conf.d'; config.mkdir()
            (config/'barge').write_bytes(b'preserve config')
            state = root/'var/lib/barge'; state.mkdir(parents=True)
            (state/'barge.key').write_bytes(b'preserve handle key')
            script = pathlib.Path(__file__).resolve().parents[2]/'nas/openrc/promote.sh'
            def promote(sequence, payload, checksum=None, sha='a'*40):
                import uuid
                stage = binary_dir/('.barge-stage.'+uuid.uuid4().hex)
                stage.mkdir()
                (stage/'barge').write_bytes(payload)
                (stage/'barge.initd').write_bytes(b'new service')
                (stage/'barge.confd').write_bytes(b'default config')
                (stage/'barge.json').write_text('{}')
                digest = checksum or hashlib.sha256(payload).hexdigest()
                return subprocess.run(['sh',str(script),str(stage),str(sequence),sha,digest],
                                      env=dict(os.environ,BARGE_INSTALL_ROOT=d),capture_output=True)
            def success(sequence, payload, sha='a'*40):
                result = promote(sequence, payload, sha=sha)
                self.assertEqual(0, result.returncode, result.stderr.decode())
                return result.stdout.decode()
            def superseded(sequence, payload, sha='a'*40):
                result = promote(sequence, payload, sha=sha)
                self.assertEqual((3, True), (result.returncode, b'not installed' in result.stdout), result)
            elf = bytearray(64); elf[:4]=b'\x7fELF'; elf[4]=1; elf[18]=40
            self.assertNotEqual(0,promote(1,bytes(elf),'0'*64).returncode)
            self.assertEqual(b'old executable',(binary_dir/'barge').read_bytes())
            # An interruption after immutable staging must be resumable.
            stage = binary_dir/'.barge-stage.interrupted'; stage.mkdir()
            (stage/'barge').write_bytes(bytes(elf))
            (stage/'barge.initd').write_bytes(b'new service')
            (stage/'barge.confd').write_bytes(b'default config')
            (stage/'barge.json').write_text('{}')
            (stage/'sha').write_text('a'*40+'\n')
            (stage/'sequence').write_text('2\n')
            releases = root/'usr/local/lib/barge/releases'; releases.mkdir(parents=True,exist_ok=True)
            stage.rename(releases/('2-'+'a'*40))
            success(2,bytes(elf))
            self.assertEqual(bytes(elf),(binary_dir/'barge').read_bytes())
            self.assertEqual('2',(binary_dir/'barge.sequence').read_text().strip())
            self.assertEqual(b'old executable',(root/'usr/local/lib/barge/previous/barge').read_bytes())
            self.assertEqual('Already installed\n', success(2, b'retry same sequence and sha'))
            self.assertEqual(bytes(elf),(binary_dir/'barge').read_bytes())
            superseded(1,b'older build')
            self.assertEqual(bytes(elf),(binary_dir/'barge').read_bytes())
            superseded(2, b'same sequence other sha', sha='b'*40)
            self.assertEqual(bytes(elf),(binary_dir/'barge').read_bytes())
            os.symlink('/interrupted',root/'usr/local/lib/barge/.current.next')
            success(3,bytes(elf)+b'next')
            self.assertEqual(bytes(elf)+b'next',(binary_dir/'barge').read_bytes())
            self.assertEqual(bytes(elf),(root/'usr/local/lib/barge/previous/barge').read_bytes())
            base = root/'usr/local/lib/barge'
            os.symlink(os.readlink(base/'previous'),base/'.rollback')
            os.replace(base/'.rollback',base/'current')
            self.assertEqual(bytes(elf),(binary_dir/'barge').read_bytes())
            superseded(3,b'stale after rollback')
            self.assertEqual(bytes(elf),(binary_dir/'barge').read_bytes())
            self.assertEqual('Already installed\n', success(2, b'current after rollback'))
            self.assertEqual('3', (base/'sequence').read_text().strip())
            self.assertEqual(b'preserve config',(config/'barge').read_bytes())
            self.assertEqual(b'preserve handle key',(state/'barge.key').read_bytes())


class ServiceTests(unittest.TestCase):
    def test_init_script_reads_conf_d_itself(self):
        # openrc-run resolves the /etc/init.d/barge symlink into the release and
        # then looks for conf.d next to the release, so the script reads it itself.
        import os
        import subprocess
        initd = pathlib.Path(__file__).resolve().parents[2]/'nas/openrc/barge.initd'
        with tempfile.TemporaryDirectory() as d:
            conf = pathlib.Path(d)/'barge'
            conf.write_text('BARGE_LEASE=30\nBARGE_CLIENTS=192.168.88.42,192.168.88.33\n')
            env = dict(os.environ, BARGE_CONF=str(conf))
            args = subprocess.run(['sh', '-c', f'. "{initd}"; printf %s "$command_args"'],
                                  env=env, check=True, capture_output=True, text=True).stdout.split()
            self.assertEqual(args[4], '30')
            self.assertEqual(args[10], '192.168.88.42,192.168.88.33')
            env['BARGE_CONF'] = str(pathlib.Path(d)/'absent')
            env.pop('BARGE_EXPORTS', None)
            args = subprocess.run(['sh', '-c', f'. "{initd}"; printf %s "$command_args"'],
                                  env=env, check=True, capture_output=True, text=True).stdout.split()
            self.assertEqual(args, ['2049', '/mnt/HD/HD_a2', '4', '64', '90', '1', '0', '501:1000', '0', '1', '0'])
            exported = subprocess.run(['sh', '-c', f'. "{initd}"; printenv BARGE_EXPORTS || true'],
                                      env=env, check=True, capture_output=True, text=True).stdout
            self.assertEqual(exported, '')
            conf.write_text('BARGE_EXPORTS=/etc/barge.exports\n')
            env['BARGE_CONF'] = str(conf)
            exported = subprocess.run(['sh', '-c', f'. "{initd}"; printenv BARGE_EXPORTS || true'],
                                      env=env, check=True, capture_output=True, text=True).stdout.strip()
            self.assertEqual(exported, '/etc/barge.exports')


FAKE_SSH = """#!/bin/sh
set -eu
dir=$FAKE_SSH_DIR
printf x >> "$dir/ssh_calls"
n=$(wc -c < "$dir/ssh_calls" | tr -d ' ')
raw="$*"
while [ $# -gt 0 ]; do
    case "$1" in
        -o|-i) shift 2 ;;
        *) break ;;
    esac
done
host=$1; shift
cmd=${1:-}
printf 'ssh %s %s\\n' "$host" "$raw" >> "$dir/calls.log"
if [ "$n" -le "${FAKE_SSH_FAIL_FIRST:-0}" ]; then
    printf 'ssh: connect to host 192.168.88.22 port 22: No route to host\\n' >&2
    exit 255
fi
case "$cmd" in
    true)
        if [ -f "$dir/fail_next_probe" ]; then
            rm -f "$dir/fail_next_probe"
            printf 'ssh: connect to host 192.168.88.22 port 22: No route to host\\n' >&2
            exit 255
        fi
        exit 0
        ;;
    "mktemp -d "*)
        printf x >> "$dir/mktemp_calls"
        m=$(wc -c < "$dir/mktemp_calls" | tr -d ' ')
        stage="/usr/local/bin/.barge-stage.try$m"
        mkdir -p "$dir/remote$stage"
        printf '%s\\n' "$stage"
        ;;
    "rm -rf -- "*)
        stage=${cmd#"rm -rf -- "}
        rm -rf -- "$dir/remote$stage"
        ;;
    sh)
        cat >/dev/null
        printf x >> "$dir/promote_calls"
        p=$(wc -c < "$dir/promote_calls" | tr -d ' ')
        if [ "${FAKE_PROMOTE_BAD_CHECKSUM:-0}" = 1 ]; then
            printf 'barge: FAILED\\nsha256sum: WARNING: 1 computed checksum did NOT match\\n' >&2
            exit 1
        fi
        if [ "$p" -le "${FAKE_SSH_FAIL_AT_PROMOTE:-0}" ]; then
            printf 'Connection closed by 192.168.88.22 port 22\\n' >&2
            exit 255
        fi
        shift 3
        stage=$1
        for f in barge barge.json barge.initd barge.confd; do
            test -f "$dir/remote$stage/$f"
        done
        printf 'Installed %s (sequence %s); activation remains manual\\n' "$3" "$2"
        ;;
    *)
        printf 'unexpected ssh command: %s\\n' "$cmd" >&2
        exit 99
        ;;
esac
"""

FAKE_SCP = """#!/bin/sh
set -eu
dir=$FAKE_SSH_DIR
printf x >> "$dir/scp_calls"
n=$(wc -c < "$dir/scp_calls" | tr -d ' ')
raw="$*"
while [ $# -gt 0 ]; do
    case "$1" in
        -q) shift ;;
        -o|-i) shift 2 ;;
        *) break ;;
    esac
done
src=$1
dst=$2
printf 'scp %s\\n' "$raw" >> "$dir/calls.log"
if [ "$n" -eq "${FAKE_SCP_FAIL_ON:-0}" ]; then
    if [ "${FAKE_SCP_FAIL_IS_CONN:-0}" = 1 ]; then
        : > "$dir/fail_next_probe"
    fi
    printf 'scp: Connection closed\\n' >&2
    exit 1
fi
remote_path=${dst#*:}
mkdir -p "$(dirname "$dir/remote$remote_path")"
cp "$src" "$dir/remote$remote_path"
"""


class DeployTests(unittest.TestCase):
    def _setup_workspace(self, tmp, env_extra=None):
        root = pathlib.Path(tmp)
        bin_dir = root / 'fakebin'
        bin_dir.mkdir()
        for name, body in (('ssh', FAKE_SSH), ('scp', FAKE_SCP)):
            p = bin_dir / name
            p.write_text(body)
            p.chmod(0o755)
        fake_state = root / 'state'
        fake_state.mkdir()
        binary = root / 'barge'
        binary.write_bytes(b'elf-payload')
        sha = 'a' * 40
        meta = {'sha': sha, 'sha256': hashlib.sha256(b'elf-payload').hexdigest(),
                'zig': '0.17.1', 'cpu': 'generic+v7a', 'target': 'arm-linux-musleabi'}
        binary.with_suffix('.json').write_text(json.dumps(meta))
        env = {'PATH': f"{bin_dir}:{os.environ.get('PATH', '')}", 'FAKE_SSH_DIR': str(fake_state)}
        if env_extra:
            env.update(env_extra)
        return binary, sha, fake_state, env

    def _run_main(self, binary, sha, env, sequence=12, expect_exc=None):
        stdout, stderr = io.StringIO(), io.StringIO()
        sleeps = []
        argv = ['deploy.py', '--binary', str(binary), '--sha', sha, '--sequence', str(sequence)]
        exc = None
        with mock.patch.dict(os.environ, env), \
             mock.patch.object(sys, 'argv', argv), \
             mock.patch('time.sleep', side_effect=sleeps.append), \
             contextlib.redirect_stdout(stdout), \
             contextlib.redirect_stderr(stderr):
            if expect_exc is None:
                deploy.main()
            else:
                with self.assertRaises(expect_exc) as ctx:
                    deploy.main()
                exc = ctx.exception
        return stdout.getvalue(), stderr.getvalue(), sleeps, exc

    def test_retry_budget_covers_at_least_two_minutes(self):
        self.assertGreaterEqual(sum(deploy.BACKOFFS), 120)

    def test_retries_ssh_255_and_logs_each_attempt(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary, sha, state, env = self._setup_workspace(tmp, {'FAKE_SSH_FAIL_FIRST': '3'})
            stdout, stderr, sleeps, _ = self._run_main(binary, sha, env)
            self.assertIn(f'Installed {sha} (sequence 12)', stdout)
            self.assertEqual(sleeps, list(deploy.BACKOFFS[:3]))
            for attempt in range(1, 5):
                self.assertIn(f'attempt {attempt}/{len(deploy.BACKOFFS) + 1}', stderr)
            self.assertEqual(stderr.count('No route to host'), 3)
            calls = (state / 'calls.log').read_text().splitlines()
            self.assertIn('-o ConnectTimeout=10 nas-root true', calls[0])
            self.assertEqual((state / 'mktemp_calls').read_text(), 'x')
            self.assertEqual((state / 'promote_calls').read_text(), 'x')

    def test_validation_failure_does_not_retry(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary, sha, state, env = self._setup_workspace(tmp, {'FAKE_PROMOTE_BAD_CHECKSUM': '1'})
            _, stderr, sleeps, exc = self._run_main(
                binary, sha, env, expect_exc=subprocess.CalledProcessError
            )
            self.assertEqual(exc.returncode, 1)
            self.assertIn('did NOT match', exc.stderr)
            self.assertIn('did NOT match', stderr)
            self.assertEqual(sleeps, [])
            self.assertEqual(stderr.count('attempt '), 1)
            self.assertEqual((state / 'mktemp_calls').read_text(), 'x')
            self.assertEqual((state / 'promote_calls').read_text(), 'x')

    def test_scp_failure_retries_only_when_ssh_probe_exits_255(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary, sha, state, env = self._setup_workspace(
                tmp, {'FAKE_SCP_FAIL_ON': '2', 'FAKE_SCP_FAIL_IS_CONN': '1'}
            )
            stdout, stderr, sleeps, _ = self._run_main(binary, sha, env)
            self.assertIn(f'Installed {sha} (sequence 12)', stdout)
            self.assertEqual(sleeps, [deploy.BACKOFFS[0]])
            self.assertEqual((state / 'mktemp_calls').read_text(), 'xx')
            self.assertEqual((state / 'scp_calls').read_text(), 'x' * 6)
            self.assertIn('attempt 1/', stderr)
            self.assertIn('attempt 2/', stderr)

        with tempfile.TemporaryDirectory() as tmp:
            binary, sha, state, env = self._setup_workspace(
                tmp, {'FAKE_SCP_FAIL_ON': '1', 'FAKE_SCP_FAIL_IS_CONN': '0'}
            )
            _, _, sleeps, exc = self._run_main(
                binary, sha, env, expect_exc=subprocess.CalledProcessError
            )
            self.assertEqual(exc.returncode, 1)
            self.assertEqual(sleeps, [])
            self.assertEqual((state / 'mktemp_calls').read_text(), 'x')
            self.assertFalse((state / 'promote_calls').exists())

    def test_promote_connection_drop_retries_from_mktemp(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary, sha, state, env = self._setup_workspace(tmp, {'FAKE_SSH_FAIL_AT_PROMOTE': '1'})
            stdout, _, sleeps, _ = self._run_main(binary, sha, env)
            self.assertIn(f'Installed {sha} (sequence 12)', stdout)
            self.assertEqual(sleeps, [deploy.BACKOFFS[0]])
            self.assertEqual((state / 'mktemp_calls').read_text(), 'xx')
            self.assertEqual((state / 'scp_calls').read_text(), 'x' * 8)
            self.assertEqual((state / 'promote_calls').read_text(), 'xx')

    def test_exhausted_retries_logs_all_attempts_and_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary, sha, state, env = self._setup_workspace(tmp, {'FAKE_SSH_FAIL_FIRST': '99'})
            _, stderr, sleeps, exc = self._run_main(
                binary, sha, env, expect_exc=subprocess.CalledProcessError
            )
            self.assertEqual(exc.returncode, 255)
            self.assertEqual(sleeps, list(deploy.BACKOFFS))
            self.assertGreaterEqual(sum(sleeps), 120)
            for attempt in range(1, len(deploy.BACKOFFS) + 2):
                self.assertIn(f'attempt {attempt}/{len(deploy.BACKOFFS) + 1}', stderr)
            self.assertIn('giving up', stderr)
            self.assertFalse((state / 'mktemp_calls').exists())

    def test_provenance_error_fails_before_ssh(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary, _, state, env = self._setup_workspace(tmp)
            _, _, sleeps, _ = self._run_main(binary, 'b' * 40, env, expect_exc=ValueError)
            self.assertEqual(sleeps, [])
            self.assertFalse((state / 'calls.log').exists())

    def test_identity_passed_to_probe_ssh_and_scp(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary, sha, state, env = self._setup_workspace(
                tmp, {'BARGE_SSH_IDENTITY': '/tmp/test-id-key'}
            )
            self._run_main(binary, sha, env)
            calls = (state / 'calls.log').read_text().splitlines()
            self.assertTrue(all('-i /tmp/test-id-key' in line for line in calls), calls)
