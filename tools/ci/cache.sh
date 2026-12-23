# Sourced by gate.sh and check.sh, from the top of the tree. A CI clone (hooks/gate, hooks/ci-main; both set
# LOCAL_CI_STATE) builds in a Zig cache of its own, emptied once it has passed 3 GB: Zig never removes a
# file from one. A run by hand keeps the cache it has.
# shellcheck shell=sh
if [ -n "${LOCAL_CI_STATE:-}" ] && [ -z "${ZIG_LOCAL_CACHE_DIR:-}" ]; then
  export ZIG_LOCAL_CACHE_DIR="$LOCAL_CI_STATE/zig-cache/${PWD##*/}"
  mkdir -p "$ZIG_LOCAL_CACHE_DIR"
  [ "$(du -sm "$ZIG_LOCAL_CACHE_DIR" | cut -f 1)" -le 3072 ] || rm -rf "$ZIG_LOCAL_CACHE_DIR"
  rm -rf .zig-cache
fi
