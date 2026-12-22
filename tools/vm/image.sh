#!/bin/sh
# Builds the Linux test guest once: kernel and initramfs in ~/.cache/barge-vm/<key> (about 130 MB), from
# Alpine 3.22, whose virt kernel is 6.12, the NAS's version: from 6.19 on a rename or unlink breaks a
# lease, so a newer kernel would test other behaviour. Prints the directory. The key covers this
# directory's scripts and the pins, so changing one builds a new image; delete the old by hand.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
mirror=https://dl-cdn.alpinelinux.org/alpine/v3.22/releases/aarch64
rootfs=alpine-minirootfs-3.22.8-aarch64.tar.gz
rootfs_sha=36091efacd083c1cf5a8c837272530bff4fc72db1fbfdef559f52de0d890bca4
kernel_sha=ebf299aa6829b15166008db24b076ac0a8b3e778c72ed66be488742aaf05d741
initramfs_sha=0f7da92ca19e6b87b8f0a250e3ce84cc8335c16b2369b18d96f68cc486d638b8
packages='alpine-baselayout busybox apk-tools musl-utils linux-virt e2fsprogs btrfs-progs nfs-utils python3 attr acl util-linux coreutils strace'
key=$(cat "$here/image.sh" "$here/build-init" "$here/run-init" | shasum -a 256 | cut -c1-12)
cache=${BARGE_VM_CACHE:-$HOME/.cache/barge-vm}
dir=$cache/$key
[ -f "$dir/done" ] && { echo "$dir"; exit 0; }
mkdir -p "$cache"
tmp=$(mktemp -d "$cache/build.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
get() { # FILE SHA256 URL
  curl -fsSL -o "$tmp/$1" "$3"
  echo "$2  $tmp/$1" | shasum -a 256 -c - >/dev/null || { echo "image.sh: $1 is not the pinned file" >&2; exit 1; }
}
get rootfs.tar.gz $rootfs_sha "$mirror/$rootfs"
get vmlinuz $kernel_sha "$mirror/netboot-3.22.8/vmlinuz-virt"
get initramfs $initramfs_sha "$mirror/netboot-3.22.8/initramfs-virt"
mkdir "$tmp/root" "$tmp/out"; mkfile -n 1g "$tmp/disk"
(cd "$tmp/root" && gzip -dc ../initramfs | cpio -id --quiet 'lib/modules/*' 2>/dev/null; tar xzf ../rootfs.tar.gz)
cp "$here/build-init" "$tmp/root/init"; cp "$here/run-init" "$tmp/root/run-init"; chmod 755 "$tmp/root/init"
echo "$packages" >"$tmp/root/packages"
(cd "$tmp/root" && find . | cpio -o -H newc --quiet 2>/dev/null | gzip -1) >"$tmp/build.gz"
echo "image.sh: building the Linux guest in $dir" >&2
perl -e 'alarm 600; exec @ARGV' qemu-system-aarch64 -M virt -accel hvf -accel tcg -cpu max -smp 4 -m 2048 \
  -nographic -no-reboot -kernel "$tmp/vmlinuz" -initrd "$tmp/build.gz" -append 'console=ttyAMA0 quiet rdinit=/init' \
  -netdev user,id=n -device virtio-net-pci,netdev=n \
  -drive if=none,id=d,file="$tmp/disk",format=raw -device virtio-blk-pci,drive=d \
  >"$tmp/console.log" 2>&1 </dev/null || true
tar xf "$tmp/disk" -C "$tmp/out" 2>/dev/null || true
[ -f "$tmp/out/done" ] || { tail -30 "$tmp/console.log" >&2; exit 1; }
rm -rf "$dir"
mv "$tmp/out" "$dir"
echo "$dir"
