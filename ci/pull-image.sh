#!/usr/bin/env bash
#
# Pulls a container image, stopping a pull that stalls and starting it again. `docker pull`, and the
# pull inside `docker run`, wait without limit on a connection that has gone quiet, while a pull
# started again opens a new one: one layer of the Linux build's image once sat 486 seconds where
# the whole pull takes under a minute (ISS-462844).
#
#   ci/pull-image.sh IMAGE
#
# An image this machine already holds is not pulled. Otherwise there are three attempts, each with a
# longer limit than the last, so a slow network that is still moving gets its time; an attempt that
# fails before its limit is retried the same way. When the last one ends without the image it exits
# 1. Run the image with `docker run --pull never`, so nothing pulls it again without a limit.
# Needs docker and timeout (GNU coreutils on a Mac that has none).
#
# DIGESTIF_PULL_LIMITS is each attempt's limit in seconds, one attempt per number, for the test.

set -euo pipefail

[ $# -eq 1 ] || {
  echo "usage: ci/pull-image.sh IMAGE" >&2
  exit 1
}
image="$1"
read -r -a limits <<<"${DIGESTIF_PULL_LIMITS:-120 180 300}"

if docker image inspect "$image" >/dev/null 2>&1; then
  exit 0
fi
command -v timeout >/dev/null 2>&1 || {
  echo "pull-image.sh: timeout not found; install GNU coreutils" >&2
  exit 1
}

attempt=0
for limit in "${limits[@]}"; do
  attempt=$((attempt + 1))
  [ "$attempt" -eq 1 ] || sleep 5
  status=0
  timeout -k 10 "$limit" docker pull "$image" || status=$?
  [ "$status" -ne 0 ] || exit 0
  case "$status" in
    124 | 137) why="was stopped at its ${limit}s limit" ;;
    *) why="failed (docker exited $status)" ;;
  esac
  echo "pull-image.sh: attempt $attempt of ${#limits[@]} to pull $image $why" >&2
done
exit 1
