#!/usr/bin/env bash
#
# Checks a built release archive carries bin/digestif-update, then stages it the way a node stages
# one (`digestif-update stage-test`, the checks in node/update/lib/stage.ml): unpack it, find
# bin/digestif, run the Node.js it carries in runtime/ by its path, self-test the binary at VERSION.
# On Linux it runs in a container of another distribution than the Alpine the binaries were built
# in, holding no Node.js at all, so a binary that needs anything of its builder, or a release that
# leans on a node found on PATH, fails here rather than on a member's machine.
#
#   ci/release-check.sh VERSION DIR
#
# DIR holds digestif-<platform>.tar.gz and the digestif-update built beside it, for this
# machine's platform.

set -euo pipefail

die() {
  echo "release-check.sh: $*" >&2
  exit 1
}

[ $# -eq 2 ] || die "usage: ci/release-check.sh VERSION DIR"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
version="$1"
dir="$(cd "$2" && pwd)"
image="debian:bookworm-slim"

archive="$(cd "$dir" && ls digestif-*.tar.gz)"
[ "$(printf '%s\n' "$archive" | wc -l)" -eq 1 ] || die "$dir holds more than one archive"
[ -f "$dir/digestif-update" ] || die "$dir holds no digestif-update"
# The archive carries the signer's tool, which a signer signs the next version with. grep reads the
# whole listing rather than quitting at the first match (-q): under pipefail a tar still writing
# the Node.js runtime's entries fails with a write error, and that reads as a missing file.
tar -tzf "$dir/$archive" | grep -E '^(\./)?bin/digestif-update$' >/dev/null ||
  die "$archive holds no bin/digestif-update"

case "$(uname -s)" in
  Linux)
    "$root/ci/pull-image.sh" "$image"
    docker run --rm --pull never -v "$dir:/release:ro" "$image" sh -euc '
      head -1 /etc/os-release
      ! command -v node
      cp /release/digestif-update /tmp/digestif-update
      chmod 755 /tmp/digestif-update
      mkdir /tmp/unpacked && tar -xzf "/release/$2" -C /tmp/unpacked
      ldd /tmp/unpacked/bin/digestif 2>&1 || true
      /tmp/digestif-update stage-test "/release/$2" --expect-version "$1"
    ' sh "$version" "$archive"
    ;;
  Darwin)
    chmod 755 "$dir/digestif-update"
    # Both copies of digestif-update carry the hardened runtime (ci/hardened-runtime.sh).
    "$(dirname "${BASH_SOURCE[0]}")/hardened-runtime.sh" check "$dir/digestif-update"
    unpacked="$(mktemp -d)"
    tar -xzf "$dir/$archive" -C "$unpacked" bin/digestif-update 2>/dev/null ||
      tar -xzf "$dir/$archive" -C "$unpacked" ./bin/digestif-update
    "$(dirname "${BASH_SOURCE[0]}")/hardened-runtime.sh" check "$unpacked/bin/digestif-update"
    "$dir/digestif-update" stage-test "$dir/$archive" --expect-version "$version"
    ;;
  *) die "no release is checked on $(uname -s)" ;;
esac
