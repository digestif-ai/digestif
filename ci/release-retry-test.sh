#!/usr/bin/env bash
#
# Tests ci/release-retry.sh against a fake `gh` answering from fixture files: a run whose only
# failed and cancelled jobs carry the not-acquired annotation is re-run, and only under `rerun`; a
# run with one job that failed for another reason, a step on its third attempt, and a run with no
# failed job are left as they stand; a failed API read exits non-zero. ci/build.slow.sh runs it; it
# needs bash and jq and no network.

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
retry="$root/ci/release-retry.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "release-retry-test.sh: $*" >&2
  exit 1
}

# The fake gh: `gh api [--paginate] [--method M] PATH [--jq EXPR]` answers GET from
# $tmp/api/PATH.json through jq, and records a POST in $tmp/posts.
mkdir -p "$tmp/bin" "$tmp/api"
cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
[ "$1" = api ] || exit 9
shift
method=GET path="" expr=.
while [ "$#" -gt 0 ]; do
  case "$1" in
    --paginate) shift ;;
    --method) method="$2"; shift 2 ;;
    --jq) expr="$2"; shift 2 ;;
    *) path="$1"; shift ;;
  esac
done
if [ "$method" = POST ]; then
  echo "$path" >>"$FAKE_GH_DIR/posts"
  exit 0
fi
file="$FAKE_GH_DIR/api/${path%%\?*}.json"
[ -f "$file" ] || { echo "fake gh: no fixture for $path" >&2; exit 1; }
jq -r "$expr" "$file"
GH
chmod 755 "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" FAKE_GH_DIR="$tmp"

repo=digestif-ai/digestif
not_acquired='[{"message":"The job was not acquired by Runner of type hosted even after multiple attempts"}]'

jobs() { # RUN ATTEMPT JSON, added to what the run's earlier attempts listed
  local file="$tmp/api/repos/$repo/actions/runs/$1/jobs.json"
  mkdir -p "${file%/*}"
  [ -f "$file" ] || echo '{"jobs":[]}' >"$file"
  jq --argjson attempt "$2" --slurpfile had "$file" \
    '{ jobs: ($had[0].jobs + (.jobs | map({ run_attempt: $attempt } + .))) }' <<<"$3" >"$file.next"
  mv "$file.next" "$file"
}
annotations() { # JOB JSON
  mkdir -p "$tmp/api/repos/$repo/check-runs/$1"
  printf '%s\n' "$2" >"$tmp/api/repos/$repo/check-runs/$1/annotations.json"
}
expect() { # WANT MODE RUN ATTEMPT
  local got
  got="$(bash "$retry" "$2" "$repo" "$3" "$4")" || fail "$2 $3 $4 exited $?: $got"
  [ "${got%%$'\n'*}" = "$1" ] || fail "$2 $3 $4 printed '$got', expected '$1'"
}
posts() { cat "$tmp/posts" 2>/dev/null || true; }

annotations 11 "$not_acquired"
annotations 12 "$not_acquired"
annotations 13 '[{"message":"Process completed with exit code 1."}]'
annotations 14 '[]'

# Only not-acquired jobs failed: one failure and one cancel, the rest passed or were skipped.
jobs 100 1 '{"jobs":[
  {"id":1,"name":"plan","conclusion":"success"},
  {"id":11,"name":"build darwin-arm64","conclusion":"failure"},
  {"id":12,"name":"test node darwin-arm64","conclusion":"cancelled"},
  {"id":2,"name":"build linux-x86_64","conclusion":"success"},
  {"id":3,"name":"publish","conclusion":"skipped"}]}'
expect "retry: build darwin-arm64, test node darwin-arm64" decide 100 1
[ -z "$(posts)" ] || fail "decide re-ran a run: $(posts)"
expect "retry: build darwin-arm64, test node darwin-arm64" rerun 100 1
[ "$(posts)" = "repos/$repo/actions/runs/100/rerun-failed-jobs" ] || fail "rerun posted: $(posts)"
: >"$tmp/posts"

# Builds still unsettled: the second attempt is retried once more, the third never.
jobs 100 2 '{"jobs":[
  {"id":11,"name":"build darwin-arm64","conclusion":"cancelled"},
  {"id":12,"name":"test node darwin-arm64","conclusion":"success"}]}'
expect "retry: build darwin-arm64" rerun 100 2
: >"$tmp/posts"
jobs 100 3 '{"jobs":[{"id":11,"name":"build darwin-arm64","conclusion":"cancelled"}]}'
expect "final: attempt 3 is the last this retries" rerun 100 3
[ -z "$(posts)" ] || fail "the third attempt was re-run"

# An attempt a newer push replaced while it was pending ran no job: the one before it is no reason to
# retry, and GitHub refuses to.
jobs 110 1 '{"jobs":[{"id":11,"name":"build darwin-arm64","conclusion":"cancelled"}]}'
expect "final: no job of attempt 2 failed" rerun 110 2
[ -z "$(posts)" ] || fail "an attempt that ran no job was re-run: $(posts)"

# A real red beside a not-acquired cancel: the run fails as it stands.
jobs 200 1 '{"jobs":[
  {"id":11,"name":"build darwin-arm64","conclusion":"cancelled"},
  {"id":13,"name":"check linux-x86_64","conclusion":"failure"}]}'
expect "final: check linux-x86_64 ended failure, not for lack of a runner" rerun 200 1
[ -z "$(posts)" ] || fail "a run with a real failure was re-run"

# The other pool's job passed first and the run ended this one: nothing failed. Beside a job no runner
# took, that one alone is what the retry is for, and a settle job only repeats what it judged.
annotations 15 '[{"message":"Canceling since a higher priority waiting request for pool-7-build-darwin-arm64 exists"},{"message":"The operation was canceled."}]'
jobs 210 1 '{"jobs":[
  {"id":15,"name":"build darwin-arm64","conclusion":"cancelled"},
  {"id":2,"name":"spare build darwin-arm64","conclusion":"success"}]}'
expect "final: no job of attempt 1 failed for lack of a runner" rerun 210 1
jobs 211 1 '{"jobs":[
  {"id":15,"name":"build darwin-arm64","conclusion":"cancelled"},
  {"id":11,"name":"check darwin-arm64","conclusion":"cancelled"},
  {"id":12,"name":"spare check darwin-arm64","conclusion":"cancelled"},
  {"id":13,"name":"settle checks","conclusion":"failure"},
  {"id":3,"name":"publish","conclusion":"skipped"}]}'
expect "retry: check darwin-arm64, spare check darwin-arm64" rerun 211 1
[ "$(posts)" = "repos/$repo/actions/runs/211/rerun-failed-jobs" ] || fail "rerun posted: $(posts)"
: >"$tmp/posts"
# Once the builds are settled the retry starts from that job, so the build the other pool ended is not
# run again. The next attempt lists that build as a copy with no annotations, which the attempt that
# ran it answers for.
annotations 17 '[]'
jobs 214 1 '{"jobs":[
  {"id":15,"name":"build darwin-arm64","conclusion":"cancelled","created_at":"2026-01-01T10:00:00Z","completed_at":"2026-01-01T10:05:00Z"},
  {"id":5,"name":"settle builds","conclusion":"success"},
  {"id":11,"name":"check darwin-arm64","conclusion":"cancelled"},
  {"id":13,"name":"settle checks","conclusion":"failure"}]}'
expect "retry: check darwin-arm64" rerun 214 1
[ "$(posts)" = "repos/$repo/actions/jobs/5/rerun" ] || fail "rerun posted: $(posts)"
: >"$tmp/posts"
jobs 214 2 '{"jobs":[
  {"id":17,"name":"build darwin-arm64","conclusion":"cancelled","created_at":"2026-01-01T10:30:00Z","completed_at":"2026-01-01T10:05:00Z"},
  {"id":6,"name":"settle builds","conclusion":"success"},
  {"id":12,"name":"check darwin-arm64","conclusion":"cancelled"},
  {"id":13,"name":"settle checks","conclusion":"failure"}]}'
expect "retry: check darwin-arm64" rerun 214 2
[ "$(posts)" = "repos/$repo/actions/jobs/6/rerun" ] || fail "the second rerun posted: $(posts)"
: >"$tmp/posts"
# The builds' attempts are not the checks': a build that got its Mac on the third attempt leaves the
# check three of its own, and no more.
settled='{"id":7,"name":"settle builds","conclusion":"success"},{"id":12,"name":"check darwin-arm64","conclusion":"cancelled"}'
jobs 215 1 '{"jobs":[{"id":11,"name":"build darwin-arm64","conclusion":"cancelled"},{"id":13,"name":"settle builds","conclusion":"failure"}]}'
jobs 215 2 '{"jobs":[{"id":11,"name":"build darwin-arm64","conclusion":"cancelled"},{"id":13,"name":"settle builds","conclusion":"failure"}]}'
jobs 215 3 "{\"jobs\":[{\"id\":1,\"name\":\"build darwin-arm64\",\"conclusion\":\"success\"},$settled]}"
expect "retry: check darwin-arm64" rerun 215 3
[ "$(posts)" = "repos/$repo/actions/jobs/7/rerun" ] || fail "the check's first retry posted: $(posts)"
: >"$tmp/posts"
jobs 215 4 "{\"jobs\":[$settled]}"
expect "retry: check darwin-arm64" decide 215 4
jobs 215 5 "{\"jobs\":[$settled]}"
expect "final: attempt 5 is the last this retries" rerun 215 5
# Builds that settled on the first attempt leave the check that attempt and two more.
jobs 214 3 "{\"jobs\":[$settled]}"
expect "final: attempt 3 is the last this retries" rerun 214 3
[ -z "$(posts)" ] || fail "a check out of attempts was re-run: $(posts)"
# A newer run of the workflow's own concurrency group ended this one: not a pool's doing.
annotations 16 '[{"message":"Canceling since a higher priority waiting request for release-refs/pull/3/merge-build exists"}]'
jobs 212 1 '{"jobs":[
  {"id":11,"name":"build darwin-arm64","conclusion":"cancelled"},
  {"id":16,"name":"build linux-x86_64","conclusion":"cancelled"}]}'
expect "final: build linux-x86_64 ended cancelled, not for lack of a runner" rerun 212 1
# A run that published is never retried, though no runner took the job it did not need: publishing
# again would drop the signatures.
jobs 213 1 '{"jobs":[
  {"id":11,"name":"spare build darwin-arm64","conclusion":"cancelled"},
  {"id":4,"status":"completed","name":"publish","conclusion":"success"}]}'
expect "final: attempt 1 published" rerun 213 1
[ -z "$(posts)" ] || fail "a run with nothing to retry was re-run: $(posts)"

# A job that timed out carries no annotation.
jobs 300 1 '{"jobs":[{"id":14,"name":"build darwin-arm64","conclusion":"timed_out"}]}'
expect "final: build darwin-arm64 ended timed_out, not for lack of a runner" rerun 300 1

# No failed job (the plan refused, say, failing the run before any job): nothing to retry.
jobs 400 1 '{"jobs":[{"id":1,"name":"plan","conclusion":"success"}]}'
expect "final: no job of attempt 1 failed" rerun 400 1
[ -z "$(posts)" ] || fail "a run with no failed job was re-run"

# An API read that fails is an error, never a verdict.
if bash "$retry" rerun "$repo" 500 1 >/dev/null 2>&1; then
  fail "a run whose jobs could not be read exited 0"
fi
jobs 600 1 '{"jobs":[{"id":99,"name":"build darwin-arm64","conclusion":"cancelled"}]}'
if bash "$retry" rerun "$repo" 600 1 >/dev/null 2>&1; then
  fail "a job whose annotations could not be read exited 0"
fi
[ -z "$(posts)" ] || fail "a run that could not be read was re-run"

echo "release-retry-test.sh: ok"
