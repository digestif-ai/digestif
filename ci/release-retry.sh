#!/usr/bin/env bash
#
# Re-runs a failed Release run whose only failures are jobs GitHub never started for lack of a
# hosted runner (docs/releases.md, A job no runner took). GitHub-hosted macOS arm64 runners run
# short: a job waits, then GitHub cancels it with the annotation "The job was not acquired by Runner
# of type hosted even after multiple attempts", and the run fails though nothing in the code is
# wrong. `.github/workflows/release-retry.yml` runs this when a Release run completes.
#
#   ci/release-retry.sh decide REPO RUN ATTEMPT   prints `retry: <jobs>` or `final: <why>`
#   ci/release-retry.sh rerun REPO RUN ATTEMPT    the same, and on `retry` re-runs what is missing
#
# REPO is owner/name, RUN the run's id and ATTEMPT the attempt that completed. A run is retried only
# when every job of that attempt that ended neither success nor skipped carries the annotation, and
# only while the step it stopped in has had fewer than three attempts: the builds count from the run's
# first, and the checks from the attempt whose `settle builds` first passed, so a build that waited
# for a Mac takes no try from the check. Then the run fails as it stands. A job that failed for any
# other reason is never retried, so a real red still fails. Two kinds of job are passed over: one
# the run ended itself because the other pool's passed first, and a `settle` job, whose failure only
# repeats how the jobs it judges ended (docs/releases.md, Two pools at once). A run whose publish
# passed is never retried, since publishing again drops every signature on the draft. It reads
# through `gh api` (ci/release-jobs.sh) and writes only the rerun. Exits non-zero when an API call
# fails.

set -euo pipefail

# shellcheck source=ci/release-jobs.sh
. "$(dirname "${BASH_SOURCE[0]}")/release-jobs.sh"

# Of each step, the builds and the checks.
max_attempts=3

die() {
  echo "release-retry.sh: $*" >&2
  exit 2
}

# The attempt the step run $2 stopped in began at: the one whose `settle builds` first passed, or 1
# while none has.
step_began() {
  local passed
  passed="$(gh api --paginate "repos/$1/actions/runs/$2/jobs?filter=all&per_page=100" \
    --jq '.jobs[] | select(.name == "settle builds" and .conclusion == "success") | (.run_attempt // 1)')" || return 1
  sort -n <<<"${passed:-1}" | sed -n 1p
}

decide() {
  local repo="$1" run="$2" attempt="$3" began jobs id conclusion name why failed="" names=""
  [[ "$attempt" =~ ^[1-9][0-9]*$ ]] || die "attempt $attempt is not a number"
  began="$(step_began "$repo" "$run")" || die "could not list the jobs of run $run"
  if [ "$((attempt - began + 1))" -ge "$max_attempts" ]; then
    echo "final: attempt $attempt is the last this retries"
    return
  fi
  jobs="$(attempt_jobs "$repo" "$run" "$attempt")" || die "could not list the jobs of run $run attempt $attempt"
  if grep -qxE $'[0-9]+\tcompleted\tsuccess\tpublish' <<<"$jobs"; then
    echo "final: attempt $attempt published"
    return
  fi
  while IFS=$'\t' read -r id _ conclusion name; do
    case "$conclusion" in "" | success | skipped | neutral) continue ;; esac
    failed=yes
    case "$name" in "settle "*) continue ;; esac
    why="$(job_end "$repo" "$id")" || die "could not read the annotations of job $id ($name)"
    case "$why" in
      superseded) ;;
      no-runner) names="${names:+$names, }$name" ;;
      *)
        echo "final: $name ended $conclusion, not for lack of a runner"
        return
        ;;
    esac
  done <<<"$jobs"
  if [ -n "$names" ]; then
    echo "retry: $names"
  elif [ -n "$failed" ]; then
    echo "final: no job of attempt $attempt failed for lack of a runner"
  else
    echo "final: no job of attempt $attempt failed"
  fi
}

# Starts the next attempt. Once the builds are settled it starts from that job, whose dependents are
# the checks and what follows them: re-running the failed jobs would also run again the build the
# other pool's ended, and wait for a Mac nothing needs.
rerun() {
  local repo="$1" run="$2" attempt="$3" jobs settled
  jobs="$(attempt_jobs "$repo" "$run" "$attempt")" || die "could not list the jobs of run $run attempt $attempt"
  settled="$(awk -F'\t' '$4 == "settle builds" && $3 == "success" { print $1 }' <<<"$jobs")"
  if [ -n "$settled" ]; then
    gh api --method POST "repos/$repo/actions/jobs/$settled/rerun" >/dev/null ||
      die "could not re-run the checks of run $run"
    echo "re-ran the checks of run $run (attempt $((attempt + 1)))"
  else
    gh api --method POST "repos/$repo/actions/runs/$run/rerun-failed-jobs" >/dev/null ||
      die "could not re-run the failed jobs of run $run"
    echo "re-ran the failed jobs of run $run (attempt $((attempt + 1)))"
  fi
}

[ "$#" -eq 4 ] || die "usage: ci/release-retry.sh decide|rerun REPO RUN ATTEMPT"
mode="$1"
repo="$2"
run="$3"
attempt="$4"
[[ "$run" =~ ^[0-9]+$ ]] || die "run $run is not a run id"

verdict="$(decide "$repo" "$run" "$attempt")"
echo "$verdict"
case "$mode" in
  decide) ;;
  rerun)
    if [ "${verdict%%:*}" = retry ]; then
      rerun "$repo" "$run" "$attempt"
    fi
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
      echo "Release run $run attempt $attempt: $verdict" >>"$GITHUB_STEP_SUMMARY"
    fi
    ;;
  *) die "unknown mode $mode" ;;
esac
