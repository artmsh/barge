#!/bin/sh
# install.sh -- copy barge and its OpenRC service to the NAS; neither enables nor starts it
set -e
cd "$(dirname "$0")/../.."
scp nas/bin/barge nas-root:/usr/local/bin/barge
scp nas/openrc/barge.initd nas-root:/etc/init.d/barge
ssh nas-root 'chmod 755 /etc/init.d/barge; [ -e /etc/conf.d/barge ] || cat > /etc/conf.d/barge' < nas/openrc/barge.confd
