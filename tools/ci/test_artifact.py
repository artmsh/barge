import hashlib
import pathlib
import tempfile
import unittest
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
            def promote(sequence, payload, checksum=None):
                import uuid
                stage = binary_dir/('.barge-stage.'+uuid.uuid4().hex)
                stage.mkdir()
                (stage/'barge').write_bytes(payload)
                (stage/'barge.initd').write_bytes(b'new service')
                (stage/'barge.confd').write_bytes(b'default config')
                (stage/'barge.json').write_text('{}')
                digest = checksum or hashlib.sha256(payload).hexdigest()
                return subprocess.run(['sh',str(script),str(stage),str(sequence),'a'*40,digest],
                                      env=dict(os.environ,BARGE_INSTALL_ROOT=d),capture_output=True)
            def success(sequence, payload):
                result = promote(sequence, payload)
                self.assertEqual(0, result.returncode, result.stderr.decode())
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
            success(1,b'older build')
            self.assertEqual(bytes(elf),(binary_dir/'barge').read_bytes())
            os.symlink('/interrupted',root/'usr/local/lib/barge/.current.next')
            success(3,bytes(elf)+b'next')
            self.assertEqual(bytes(elf)+b'next',(binary_dir/'barge').read_bytes())
            self.assertEqual(bytes(elf),(root/'usr/local/lib/barge/previous/barge').read_bytes())
            base = root/'usr/local/lib/barge'
            os.symlink(os.readlink(base/'previous'),base/'.rollback')
            os.replace(base/'.rollback',base/'current')
            self.assertEqual(bytes(elf),(binary_dir/'barge').read_bytes())
            success(3,b'stale after rollback')
            self.assertEqual(bytes(elf),(binary_dir/'barge').read_bytes())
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
            args = subprocess.run(['sh', '-c', f'. "{initd}"; printf %s "$command_args"'],
                                  env=env, check=True, capture_output=True, text=True).stdout.split()
            self.assertEqual(args, ['2049', '/mnt/HD/HD_a2', '4', '64', '90', '1', '0', '501:1000', '0', '1', '0'])
