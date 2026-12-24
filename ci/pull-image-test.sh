#!/usr/bin/env bash
#
# Tests ci/pull-image.sh against a fake `docker`: a pull that stalls is stopped at its limit and
# started again, one that fails is retried, one that never succeeds fails after the last attempt, and
# an image already here is not pulled. ci/build.slow.sh runs it; it needs bash and timeout, and no
# docker and no network.

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "pull-image-test.sh: $*" >&2
  [ ! -f "$tmp/out" ] || cat "$tmp/out" >&2
  exit 1
}

# The fake docker: `docker image inspect` succeeds when $FAKE_DIR/held exists; the Nth `docker pull`
# does what the Nth word of $FAKE_DIR/plan says (ok, fail or stall) and is recorded in
# $FAKE_DIR/pulls. The fake sleep makes the wait between attempts nothing.
mkdir "$tmp/bin"
cat >"$tmp/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  image) [ -e "$FAKE_DIR/held" ] && exit 0 || exit 1 ;;
  pull) echo "$2" >>"$FAKE_DIR/pulls" ;;
  *) exit 9 ;;
esac
read -r -a plan <"$FAKE_DIR/plan"
n="$(wc -l <"$FAKE_DIR/pulls")"
case "${plan[$((n - 1))]}" in
  ok) exit 0 ;;
  fail) exit 1 ;;
  stall) exec /bin/sleep 60 ;;
esac
DOCKER
printf '#!/bin/sh\nexit 0\n' >"$tmp/bin/sleep"
chmod 755 "$tmp/bin/docker" "$tmp/bin/sleep"

# run PLAN: the script's exit status in $status, its output in $tmp/out, its pulls in $pulls.
run() {
  echo "$1" >"$tmp/plan"
  : >"$tmp/pulls"
  status=0
  PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp" DIGESTIF_PULL_LIMITS="1 1 1" \
    bash "$root/ci/pull-image.sh" some/image:tag >"$tmp/out" 2>&1 || status=$?
  pulls="$(grep -cx 'some/image:tag' "$tmp/pulls" || true)"
}

expect() {
  [ "$status" -eq "$2" ] || fail "$1: exited $status, not $2"
  [ "$pulls" -eq "$3" ] || fail "$1: pulled $pulls times, not $3"
}

run "ok"
expect "a pull that works" 0 1

run "stall ok"
expect "a pull that stalls once" 0 2
grep -qF 'attempt 1 of 3 to pull some/image:tag was stopped at its 1s limit' "$tmp/out" ||
  fail "a stalled pull is not reported"

run "fail ok"
expect "a pull that fails once" 0 2
grep -qF 'failed (docker exited 1)' "$tmp/out" || fail "a failed pull is not reported"

run "stall fail stall"
expect "a pull that never works" 1 3

touch "$tmp/held"
run "fail"
expect "an image already here" 0 0
rm "$tmp/held"

# Every image a release script runs is pulled here first, and `docker run` never pulls.
for script in release-linux.sh release-check.sh; do
  grep -qF 'ci/pull-image.sh" "$image"' "$root/ci/$script" || fail "ci/$script does not pull with ci/pull-image.sh"
  if grep 'docker run' "$root/ci/$script" | grep -v '^ *#' | grep -vF -- '--pull never'; then
    fail "ci/$script runs an image docker may pull without a limit"
  fi
done

echo "pull-image-test.sh: ok"
