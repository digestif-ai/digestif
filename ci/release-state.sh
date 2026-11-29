#!/usr/bin/env bash
#
# The one read of a GitHub release's state: prints `draft`, `prerelease`, `published` or `absent`
# for the release TAG, and exits 1 having printed nothing when gh fails for any reason other than
# the release not existing. A read that fails is never an answer: a rate limit, an expired token or
# a network error read as `absent` or as "not published" lets a caller rebuild, overwrite or report
# gone a release that is published. ci/release.sh and the plan steps of
# .github/workflows/release.yml and relay-release.yml read a release through it; ci/build.slow.sh
# tests it in ci/release-channel-test.sh.
#
#   ci/release-state.sh TAG [--repo OWNER/NAME]
#
# A token that sees published releases only (a read-only one) reads a draft as `absent`.

set -euo pipefail

tag=""
repo_args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) [ $# -ge 2 ] || { echo "usage: ci/release-state.sh TAG [--repo OWNER/NAME]" >&2; exit 2; }
      repo_args=(--repo "$2"); shift 2 ;;
    -*) echo "usage: ci/release-state.sh TAG [--repo OWNER/NAME]" >&2; exit 2 ;;
    *) [ -z "$tag" ] || { echo "usage: ci/release-state.sh TAG [--repo OWNER/NAME]" >&2; exit 2; }
      tag="$1"; shift ;;
  esac
done
[ -n "$tag" ] || { echo "usage: ci/release-state.sh TAG [--repo OWNER/NAME]" >&2; exit 2; }

err="$(mktemp "${TMPDIR:-/tmp}/release-state.XXXXXX")"
trap 'rm -f "$err"' EXIT
if state="$(gh release view "$tag" ${repo_args[@]+"${repo_args[@]}"} --json isDraft,isPrerelease \
  --jq 'if .isDraft then "draft" elif .isPrerelease then "prerelease" else "published" end' \
  2>"$err")"; then
  case "$state" in
    draft | prerelease | published) echo "$state" ;;
    *)
      echo "release-state.sh: gh answered '$state' for the release $tag" >&2
      exit 1
      ;;
  esac
elif grep -qi 'not found' "$err"; then
  echo absent
else
  cat "$err" >&2
  echo "release-state.sh: could not read the release $tag" >&2
  exit 1
fi
