#!/usr/bin/env bash
#
# The macOS digestif-update is signed with the hardened runtime (docs/releases.md, The signing
# job): a signer's Keychain items trust the pinned copy by its code identity, and whoever starts
# that copy chooses its environment, so dyld must not load the libraries DYLD_INSERT_LIBRARIES
# names into it, which it does for a binary signed without the runtime (the ad-hoc signature the
# arm64 linker leaves). The signature stays ad-hoc: the runtime needs no certificate.
#
#   ci/hardened-runtime.sh sign FILE    re-sign FILE ad-hoc with the runtime, then check it
#   ci/hardened-runtime.sh check FILE   refuse FILE unless its signature carries the runtime
#
# Checked as `signer install` checks the copy it pins (node/update/lib/signing_job.ml, hardened):
# the runtime flag, and none of the entitlements that hand back what it takes away. DIG-740

set -euo pipefail

die() {
  echo "hardened-runtime.sh: $*" >&2
  exit 1
}

[ $# -eq 2 ] || die "usage: ci/hardened-runtime.sh sign|check FILE"
mode="$1"
file="$2"
[ -f "$file" ] || die "$file does not exist"

check() {
  local display entitlements
  # codesign -d writes what it displays to stderr.
  display="$(/usr/bin/codesign -dv "$file" 2>&1)" || die "codesign could not read $file: $display"
  grep -E '^CodeDirectory .*flags=0x[0-9a-fA-F]+\([^)]*runtime' <<<"$display" >/dev/null ||
    die "$file is signed without the hardened runtime: $(grep -E '^CodeDirectory' <<<"$display" || echo "$display")"
  entitlements="$(/usr/bin/codesign -d --entitlements - --xml "$file" 2>/dev/null)" ||
    die "codesign could not read the entitlements of $file"
  for e in com.apple.security.cs.allow-dyld-environment-variables \
    com.apple.security.cs.disable-library-validation com.apple.security.get-task-allow; do
    if grep -F "$e" <<<"$entitlements" >/dev/null; then
      die "$file carries $e"
    fi
  done
  echo "$file: $(grep -E '^CodeDirectory' <<<"$display")"
}

case "$mode" in
  sign)
    chmod u+w "$file"
    /usr/bin/codesign --force --sign - --options runtime "$file"
    check
    ;;
  check) check ;;
  *) die "usage: ci/hardened-runtime.sh sign|check FILE" ;;
esac
