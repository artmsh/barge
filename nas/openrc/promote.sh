#!/bin/sh
# Installs a verified, immutable release. One symlink publishes binary, service
# and provenance together. The running process and persistent state are untouched.
# Exit 3: a release with this sequence or a later one is there; nothing was installed.
set -eu
root=${BARGE_INSTALL_ROOT:-}
bin=$root/usr/local/bin
base=$root/usr/local/lib/barge
stage=$1 sequence=$2 source_sha=$3 checksum=$4
case "$stage" in "$bin"/.barge-stage.*) ;; *) exit 2;; esac
case "$sequence" in ''|*[!0-9]*) exit 2;; esac
[ "${#source_sha}" = 40 ]
case "$source_sha" in *[!0-9a-f]*) exit 2;; esac
mkdir -p "$root/run" "$base/releases" "$root/etc/init.d" "$root/etc/conf.d"
exec 9>"$root/run/barge-deploy.lock"
flock -x 9
# Run only after durable publication, including an interrupted install
# resumed at the same sequence. Never guess when the service is live
# but its executable cannot be identified.
prune() {
    [ -d "$base/current" ] && [ -d "$base/previous" ] || return 0
    running=
    if [ -f "$root/run/barge.pid" ]; then
        pid=$(cat "$root/run/barge.pid") || return 0
        case "$pid" in ''|*[!0-9]*) return 0;; esac
        running=$root/proc/$pid/exe
        [ -f "$running" ] || return 0
    fi
    for dir in "$base"/releases/*; do
        [ -d "$dir" ] && [ ! -L "$dir" ] || continue
        # Compare inodes so relative symlinks and aliased paths work too.
        if [ "$dir" -ef "$base/current" ] || [ "$dir" -ef "$base/previous" ]; then continue; fi
        if [ -n "$running" ] && [ "$dir/barge" -ef "$running" ]; then continue; fi
        # A manual launch need not have an OpenRC pidfile.
        for exe in "$root"/proc/[0-9]*/exe; do
            if [ "$dir/barge" -ef "$exe" ]; then continue 2; fi
        done
        # Only directories produced by this installer are ours to remove.
        name=${dir##*/}
        if [ "$name" != legacy ]; then
            number=${name%%-*} hash=${name#*-}
            case "$number" in ''|*[!0-9]*) continue;; esac
            case "$hash" in *[!0-9a-f]*) continue;; esac
            [ "${#hash}" = 40 ] && [ "$name" = "$number-$hash" ] || continue
            [ "$(cat "$dir/sequence" 2>/dev/null)" = "$number" ] || continue
            [ "$(cat "$dir/sha" 2>/dev/null)" = "$hash" ] || continue
        else
            [ "$(cat "$dir/sha" 2>/dev/null)" = legacy ] || continue
        fi
        rm -rf -- "$dir" || echo "Cannot prune $dir" >&2
    done
}
previous=$(cat "$base/sequence" 2>/dev/null || cat "$base/current/sequence" 2>/dev/null || cat "$bin/barge.sequence" 2>/dev/null || echo 0)
current=$(cat "$base/current/sequence" 2>/dev/null || echo 0)
[ "$current" -le "$previous" ] || previous=$current
if [ "$sequence" -le "$previous" ]; then
    if [ "$sequence" -eq "$current" ] && [ "$(cat "$base/current/sha" 2>/dev/null || true)" = "$source_sha" ]; then
        if [ "$(cat "$base/sequence" 2>/dev/null || echo 0)" -lt "$sequence" ]; then
            printf '%s\n' "$sequence" > "$base/.sequence.next"
            mv -fT "$base/.sequence.next" "$base/sequence"
            sync
        fi
        prune
        echo 'Already installed'
        exit 0
    fi
    echo "Superseded deployment; not installed (sequence $sequence, the NAS has had $previous)"
    exit 3
fi
printf '%s  %s\n' "$checksum" "$stage/barge" | sha256sum -c -
[ "$(od -An -tu1 -j4 -N1 "$stage/barge" | tr -d ' ')" = 1 ]
[ "$(od -An -tu1 -j18 -N1 "$stage/barge" | tr -d ' ')" = 40 ]
[ "$(od -An -tx1 -N4 "$stage/barge" | tr -d ' \n')" = 7f454c46 ]
chmod 755 "$stage/barge" "$stage/barge.initd"
printf '%s\n' "$source_sha" > "$stage/sha"
printf '%s\n' "$sequence" > "$stage/sequence"
release=$base/releases/$sequence-$source_sha
# Bootstrap through an immutable copy of the pre-CI installation. Each replaced
# path still resolves to identical old bytes until current is atomically switched.
if [ ! -e "$base/current" ]; then
    legacy=$base/releases/legacy
    mkdir -p "$legacy"
    [ ! -f "$bin/barge" ] || cp -p "$bin/barge" "$legacy/barge"
    [ ! -f "$root/etc/init.d/barge" ] || cp -p "$root/etc/init.d/barge" "$legacy/barge.initd"
    printf '%s\n' "$previous" > "$legacy/sequence"
    printf 'legacy\n' > "$legacy/sha"
    printf '{}\n' > "$legacy/barge.json"
    ln -s "$legacy" "$base/current"
fi
# This rename stays on /usr/local's filesystem; no partially copied executable
# can ever become current. All release data is durable before publication.
if [ -e "$release" ]; then
    # Resume after an interruption between staging and publication.
    printf '%s  %s\n' "$checksum" "$release/barge" | sha256sum -c -
    for name in sha sequence barge.initd barge.confd barge.json; do
        cmp "$stage/$name" "$release/$name"
    done
    rm -rf -- "$stage"
else
    mv "$stage" "$release"
fi
sync
for name in barge barge.json; do
    rm -f "$bin/.$name.next"
    ln -s "$base/current/$name" "$bin/.$name.next"
    mv -fT "$bin/.$name.next" "$bin/$name"
done
for name in sha sequence; do
    rm -f "$bin/.barge.$name.next"
    ln -s "$base/current/$name" "$bin/.barge.$name.next"
    mv -fT "$bin/.barge.$name.next" "$bin/barge.$name"
done
rm -f "$root/etc/init.d/.barge.next"
ln -s "$base/current/barge.initd" "$root/etc/init.d/.barge.next"
mv -fT "$root/etc/init.d/.barge.next" "$root/etc/init.d/barge"
[ -f "$root/etc/conf.d/barge" ] || cp "$release/barge.confd" "$root/etc/conf.d/barge"
old=$(readlink "$base/current")
rm -f "$base/.previous.next" "$base/.current.next"
ln -s "$old" "$base/.previous.next"
mv -fT "$base/.previous.next" "$base/previous"
ln -s "$release" "$base/.current.next"
mv -fT "$base/.current.next" "$base/current"
printf '%s\n' "$sequence" > "$base/.sequence.next"
mv -fT "$base/.sequence.next" "$base/sequence"
sync
prune
echo "Installed $source_sha (sequence $sequence); activation remains manual"
