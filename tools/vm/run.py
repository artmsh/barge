#!/usr/bin/env python3
"""Runs a command as root in a throwaway Linux 6.12 guest and exits with its code.

  tools/vm/run.py [--timeout S] [--mem MB] [--cpus N] [--tcg] DIR COMMAND...

DIR is shared read-write as /host, the working directory; COMMAND is one shell line. The guest has fresh ext4
(/ext4) and btrfs (/btrfs, reflinks) filesystems of 6 GiB, python3, strace and nfs-utils, a loopback
network only, and nothing that outlives the run. --tcg emulates a cortex-a72, which, unlike Apple's CPUs,
also runs the 32-bit ARM binaries built for the NAS. Exit 124 is a timeout, 125 a guest that never ran COMMAND.
"""
import argparse, shutil, subprocess, sys, tempfile, time
from pathlib import Path

here = Path(__file__).resolve().parent


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--timeout", type=float, default=300)
    p.add_argument("--mem", type=int, default=2048)
    p.add_argument("--cpus", type=int, default=4)
    p.add_argument("--tcg", action="store_true")
    p.add_argument("dir")
    p.add_argument("command", nargs=argparse.REMAINDER)
    a = p.parse_args()
    if not a.command:
        p.error("no command")
    image = subprocess.run([here / "image.sh"], stdout=subprocess.PIPE, text=True, check=True).stdout.strip()
    job = Path(tempfile.mkdtemp(prefix="barge-vm."))
    try:
        (job / "job").mkdir()
        (job / "job/cmd").write_text(" ".join(a.command) + "\n")
        out = job / "job/out"
        out.touch()
        for d in ("a", "b"):
            with open(job / d, "wb") as f:
                f.truncate(6 << 30)
        cpu = ["-accel", "tcg", "-cpu", "cortex-a72"] if a.tcg else ["-accel", "hvf", "-cpu", "host"]
        qemu = ["qemu-system-aarch64", "-M", "virt", *cpu, "-smp", str(a.cpus), "-m", str(a.mem), "-nographic", "-no-reboot", "-nic", "none",
                "-kernel", f"{image}/vmlinuz", "-initrd", f"{image}/initramfs.gz", "-append", "console=ttyAMA0 quiet panic=-1 rdinit=/init"]
        for tag, path in (("job", job / "job"), ("host", Path(a.dir).resolve())):
            qemu += ["-fsdev", f"local,id={tag},path={path},security_model=none,multidevs=remap", "-device", f"virtio-9p-pci,fsdev={tag},mount_tag={tag}"]
        for d in ("a", "b"):
            qemu += ["-drive", f"if=none,id={d},file={job / d},format=raw,cache=unsafe", "-device", f"virtio-blk-pci,drive={d}"]
        with open(job / "console", "wb") as console:
            vm = subprocess.Popen(qemu, stdin=subprocess.DEVNULL, stdout=console, stderr=console)
        end, late = time.monotonic() + a.timeout, False
        with open(out, "rb") as f:
            try:
                while True:
                    ended = vm.poll() is not None
                    data = f.read()
                    sys.stdout.buffer.write(data)
                    sys.stdout.buffer.flush()
                    if ended and not data:
                        break
                    if time.monotonic() > end and not ended:
                        late = True
                        vm.kill()
                        vm.wait()
                    elif not data:
                        time.sleep(0.05)
            finally:
                if vm.poll() is None:
                    vm.kill()
                    vm.wait()
        rc = job / "job/rc"
        if rc.exists():
            return int(rc.read_text())
        sys.stderr.write((job / "console").read_text(errors="replace")[-3000:])
        print(f"run.py: {'timed out after %g s' % a.timeout if late else 'the guest ended without an exit code'}", file=sys.stderr)
        return 124 if late else 125
    finally:
        shutil.rmtree(job, ignore_errors=True)


sys.exit(main())
