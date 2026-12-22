#!/bin/bash
# cutover.sh -- move the NAS from kernel nfsd (NFSv3) to barge (NFSv4.1) on 2049.
# Needs: nas/openrc/install.sh already run; ~/projects/infra branch barge-nfs41 built.
# laptop-asus has kernel.hung_task_panic=1, so its NFS consumers stop and its
# mounts come off before nfsd goes away; nothing is left blocked on a dead server.
set -euo pipefail
units="jellyfin rtorrent flood docker-calibre-web docker-flib-web docker-icloudpd"
mounts="/mnt/movies /mnt/tvshows /mnt/media /mnt/private /mnt/books"

echo "== laptop-asus: stop NFS consumers, unmount"
ssh laptop-asus "systemctl stop $units && for m in $mounts; do umount \$m; done; ! grep -q ' nfs ' /proc/mounts"

echo "== Mac: unmount the v3 mounts"
for v in /Volumes/backups /Volumes/private; do mount | grep " $v " >/dev/null && { umount "$v" || diskutil unmount force "$v"; }; done

echo "== NAS: nfsd off, barge on"
ssh nas-root 'rc-service nfs stop && rc-update del nfs default \
  && ! netstat -tln | grep -q ":2049 " \
  && rc-update add barge default && rc-service barge start && sleep 1 \
  && netstat -tln | grep ":2049 " && tail -3 /var/log/barge.log'

echo "== laptop-asus: NFSv4.1 mounts (infra barge-nfs41), consumers back"
(cd ~/projects/infra && git checkout -q barge-nfs41 && ./services/nixos-laptop-asus/deploy.sh switch)
ssh laptop-asus "systemctl start $units && grep ' nfs4 ' /proc/mounts && ls /mnt/movies | head -3 && touch /mnt/media/.barge-check && rm /mnt/media/.barge-check && echo 'laptop-asus: OK'"

echo "== Mac: mount at 4.1 (sudo)"
sudo mkdir -p /Volumes/backups /Volumes/private
sudo mount -t nfs -o vers=4.1,namedattr,soft,intr 192.168.88.22:/backups /Volumes/backups
sudo mount -t nfs -o vers=4.1,namedattr,soft,intr 192.168.88.22:/private /Volumes/private
ls /Volumes/private | head -3 && echo "Mac: OK"

# Rollback:
#   ssh nas-root 'rc-service barge stop; rc-update del barge default; rc-update add nfs default; rc-service nfs start'
#   (cd ~/projects/infra && git checkout -q main && ./services/nixos-laptop-asus/deploy.sh switch)
