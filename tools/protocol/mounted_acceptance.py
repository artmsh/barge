#!/usr/bin/env python3
"""Linux mounted-client checks on a disposable NFSv4.2 export only.

Usage: mounted_acceptance.py MOUNT {supported,unsupported}
"""
import errno
import os
import pathlib
import subprocess
import sys

mount = pathlib.Path(sys.argv[1])
source = mount/'barge-acceptance-mounted-source'
copy = mount/'barge-acceptance-mounted-copy'
clone = mount/'barge-acceptance-mounted-clone'
with source.open('wb') as f:
    f.write(b'A'*4096)
    f.seek(12288)
    f.write(b'B'*4096)
    f.flush(); os.fsync(f.fileno())
subprocess.run(['fallocate','-l','16384',str(source)],check=True)
subprocess.run(['fallocate','-p','-o','4096','-l','8192',str(source)],check=True)
with source.open('rb') as f:
    assert os.lseek(f.fileno(),4096,os.SEEK_HOLE) == 4096
    assert os.lseek(f.fileno(),4096,os.SEEK_DATA) == 12288
    assert f.read() == b'B'*4096
subprocess.run(['cp','--sparse=always',str(source),str(copy)],check=True)
expected = b'A'*4096+b'\0'*8192+b'B'*4096
assert source.read_bytes() == copy.read_bytes() == expected
result = subprocess.run(['cp','--reflink=always',str(source),str(clone)],capture_output=True)
if sys.argv[2] == 'supported':
    assert result.returncode == 0, result.stderr
    assert clone.read_bytes() == expected
    with clone.open('r+b') as f: f.write(b'C')
    assert source.read_bytes() == expected
else:
    assert result.returncode != 0 and b'not supported' in result.stderr.lower(), result.stderr
print('mounted NFSv4.2: allocation, hole punch, SEEK_DATA/HOLE, sparse copy, content and CLONE '+sys.argv[2]+': PASS')
