#!/usr/bin/env bash
#
# Judges one step of a Release run whose jobs may have run on two hosted pools at once
# (docs/releases.md, Two pools at once), once every one of them has ended:
#
#   ci/release-settle.sh build|check REPO RUN ATTEMPT [PLATFORMS_JSON]
#
# A platform's jobs are `<step> <platform>` and, where a version asked the other pool too,
# `spare <step> <platform>`. The step passes when every platform has a job that passed and no job
# ended for any reason but the two that say nothing about the code: no runner took it, or the other
# pool's passed first and ended it. So a job that failed fails the release whatever its twin said.
#
# `build` prints, as one line of JSON, the platforms each with the `artifact` that holds its archive: the
# platform's own build when that passed, the spare's otherwise. Every later job takes the archive by
# that name, which is what makes the archive checked the one published. Exits 1 when the step did
# not pass, and 2 when it could not be judged.

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=ci/release-jobs.sh
. "$here/release-jobs.sh"

# GitHub can list a job as unfinished for a moment after the job that needs it starts.
reads="${DIGESTIF_SETTLE_READS:-10}"

die() {
  echo "release-settle.sh: $*" >&2
  exit 2
}
refuse() {
  echo "::error::$*" >&2
  exit 1
}

{ [ "$#" -ge 4 ] && [ "$#" -le 5 ]; } || die "usage: ci/release-settle.sh build|check REPO RUN ATTEMPT [PLATFORMS_JSON]"
step="$1"
repo="$2"
run="$3"
attempt="$4"
platforms="${5:-$here/platforms.json}"
case "$step" in build | check) ;; *) die "unknown step $step" ;; esac

# Sets $jobs to this step's jobs, once all of them have ended.
read_jobs() {
  local all try
  for ((try = 1; try <= reads; try++)); do
    [ "$try" = 1 ] || sleep 3
    all="$(attempt_jobs "$repo" "$run" "$attempt")" || die "could not list the jobs of run $run attempt $attempt"
    jobs="$(awk -F'\t' -v s="$step " 'index($4, s) == 1 || index($4, "spare " s) == 1' <<<"$all")"
    [ -n "$jobs" ] || die "run $run attempt $attempt has no $step job"
    awk -F'\t' '$2 != "completed" { open = 1 } END { exit open }' <<<"$jobs" && return
  done
  die "a $step job of run $run attempt $attempt still reads as unfinished"
}

# Whether the job named $1 passed.
passed() {
  awk -F'\t' -v n="$1" '$4 == n && $3 == "success" { yes = 1 } END { exit !yes }' <<<"$jobs"
}

read_jobs
while IFS=$'\t' read -r id _ conclusion name; do
  case "$conclusion" in success | skipped) continue ;; esac
  why="$(job_end "$repo" "$id")" || die "could not read why job $id ($name) ended"
  [ "$why" != other ] || refuse "$name ended $conclusion, not for lack of a runner"
  echo "release-settle.sh: $name ended $why" >&2
done <<<"$jobs"

artifacts='{}'
for p in $(jq -r '.platforms[].platform' "$platforms"); do
  if passed "$step $p"; then
    artifact="release-$p"
  elif passed "spare $step $p"; then
    artifact="release-spare-$p"
  else
    refuse "no $step of $p passed: no runner took it"
  fi
  artifacts="$(jq -c --arg p "$p" --arg a "$artifact" '.[$p] = $a' <<<"$artifacts")"
done
[ "$step" = build ] || exit 0
jq -c --argjson a "$artifacts" '[ .platforms[] | . + { artifact: $a[.platform] } ]' "$platforms"
