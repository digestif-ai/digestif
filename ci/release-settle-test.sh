#!/usr/bin/env bash
#
# Tests ci/release-settle.sh and ci/release-spares.sh (docs/releases.md, Two pools at once) against a
# fake `gh`: a platform is settled by either pool's job, and its archive is the one that job built; a
# job that failed for any reason but a runner fails the step whatever its twin said; a platform no
# runner took fails it. ci/build.slow.sh runs it; it needs bash and jq and no network.

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "release-settle-test.sh: $*" >&2
  exit 1
}

# The fake gh answers a job list from $tmp/jobs.json, and a job's annotations by its id: 1xx no runner
# took, 2xx the other pool ended, and any other a plain failure. 999 cannot be read.
mkdir "$tmp/bin"
cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
path="$3"
filter="$5"
case "$path" in
  "repos/o/r/actions/runs/7/jobs?filter=all&per_page=100") jq -r "$filter" "$GH_JOBS" ;;
  */check-runs/999/annotations) exit 1 ;;
  */check-runs/1??/annotations) jq -r "$filter" <<<'[{"message":"The job was not acquired by Runner of type hosted even after multiple attempts"}]' ;;
  */check-runs/2??/annotations) jq -r "$filter" <<<'[{"message":"Canceling since a higher priority waiting request for pool-7-build-mac exists"}]' ;;
  */annotations) jq -r "$filter" <<<'[{"message":"Process completed with exit code 1."}]' ;;
  *) exit 9 ;;
esac
GH
chmod 755 "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" GH_JOBS="$tmp/jobs.json" DIGESTIF_SETTLE_READS=1

platforms="$tmp/platforms.json"
cat >"$platforms" <<'JSON'
{ "platforms": [
  { "platform": "mac", "runner": "mac-new", "retry_runner": "mac-old" },
  { "platform": "linux", "runner": "ubuntu" }
] }
JSON

# settle WANT_CODE WANT STEP JOB...: each job is `id|name|conclusion`, or `id|name|` while it runs.
# WANT is the artifacts printed on 0, and words of the refusal otherwise.
settle() {
  local code="$1" want="$2" step="$3" got status=0
  shift 3
  printf '%s\n' "$@" | jq -R 'split("|") | { id: (.[0] | tonumber), name: .[1],
      status: (if .[2] == "" then "in_progress" else "completed" end),
      conclusion: (if .[2] == "" then null else .[2] end) }' | jq -s '{ jobs: . }' >"$GH_JOBS"
  got="$(bash "$root/ci/release-settle.sh" "$step" o/r 7 1 "$platforms" 2>"$tmp/stderr")" || status=$?
  [ "$status" = "$code" ] || fail "$*: exited $status, expected $code: $(cat "$tmp/stderr")"
  if [ "$code" = 0 ]; then
    [ -z "$got" ] || got="$(jq -r 'map(.artifact) | join(" ")' <<<"$got")"
    [ "$got" = "$want" ] || fail "$*: took '$got', expected '$want'"
  else
    [ -z "$got" ] || fail "$*: refused, yet printed $got"
    grep -qF "$want" "$tmp/stderr" || fail "$*: said '$(cat "$tmp/stderr")', expected '$want'"
  fi
}

plan="1|plan|success"
linux="2|build linux|success"
settle 0 "release-mac release-linux" build "$plan" "$linux" "3|build mac|success" "200|spare build mac|cancelled"
settle 0 "release-spare-mac release-linux" build "$plan" "$linux" "200|build mac|cancelled" "3|spare build mac|success"
settle 0 "release-spare-mac release-linux" build "$plan" "$linux" "100|build mac|cancelled" "3|spare build mac|success"
settle 0 "release-mac release-linux" build "$plan" "$linux" "3|build mac|success" "4|spare build mac|success"
# A dry run has no spare: its job is skipped under the name the matrix never filled in.
settle 0 "release-mac release-linux" build "$plan" "$linux" "3|build mac|success" "5|spare build|skipped"

# A job that failed fails the step though its twin passed, on either pool.
settle 1 "spare build mac ended failure" build "$plan" "$linux" "3|build mac|success" "300|spare build mac|failure"
settle 1 "build mac ended failure" build "$plan" "$linux" "300|build mac|failure" "3|spare build mac|success"
settle 1 "build mac ended cancelled" build "$plan" "$linux" "300|build mac|cancelled" "3|spare build mac|success"
settle 1 "no build of mac passed" build "$plan" "$linux" "100|build mac|cancelled" "101|spare build mac|cancelled"
settle 1 "no build of linux passed" build "$plan" "3|build mac|success"

# A retried attempt: a job it did not run again is listed as a copy with a new id and no annotations,
# or not listed yet, and the attempt that ran it answers either way.
for copy in '' ',{"id":300,"name":"build mac","run_attempt":2,"status":"completed","conclusion":"cancelled","created_at":"2026-01-01T10:30:00Z","completed_at":"2026-01-01T10:05:00Z"}'; do
  cat >"$GH_JOBS" <<JSON
{ "jobs": [
  {"id":200,"name":"build mac","run_attempt":1,"status":"completed","conclusion":"cancelled","created_at":"2026-01-01T10:00:00Z","completed_at":"2026-01-01T10:05:00Z"},
  {"id":3,"name":"spare build mac","run_attempt":1,"status":"completed","conclusion":"success"},
  {"id":301,"name":"build linux","run_attempt":1,"status":"completed","conclusion":"failure"},
  {"id":2,"name":"build linux","run_attempt":2,"status":"completed","conclusion":"success"}$copy ] }
JSON
  got="$(bash "$root/ci/release-settle.sh" build o/r 7 2 "$platforms" 2>"$tmp/stderr" | jq -r 'map(.artifact) | join(" ")')" ||
    fail "a retried attempt did not settle: $(cat "$tmp/stderr")"
  [ "$got" = "release-spare-mac release-linux" ] || fail "a retried attempt took '$got'"
done

# What cannot be read is no answer.
settle 2 "still reads as unfinished" build "$plan" "$linux" "3|build mac|success" "4|spare build mac|"
settle 2 "could not read why job 999" build "$plan" "$linux" "3|build mac|success" "999|spare build mac|cancelled"
settle 2 "has no check job" check "$plan" "$linux"

# The check judges its own jobs alone and names no archive.
settle 0 "" check "300|build mac|failure" "2|check linux|success" "200|check mac|cancelled" "3|spare check mac|success"
settle 1 "check linux ended failure" check "300|check linux|failure" "3|check mac|success"

spares="$(bash "$root/ci/release-spares.sh" '[{"platform":"mac","runner":"a","retry_runner":"b","artifact":"x"},{"platform":"linux","runner":"c"}]')"
[ "$spares" = '[{"platform":"mac","runner":"b","retry_runner":"a","artifact":"x"}]' ] || fail "the spares are $spares"

echo "release-settle-test.sh: ok"
