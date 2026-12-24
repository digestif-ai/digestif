#!/usr/bin/env bash
#
# Tests which test nodes a version runs on and what their run says (docs/releases.md, Test nodes):
# ci/test-nodes.sh gives a platform with a retry_runner a spare node on the other pool;
# `ci/release.sh test-nodes` takes either node's yes without waiting for one no runner took, hears
# out a node that started, and lets either node's no fail the version; `ci/release.sh publish`
# cancels a run still waiting for a runner. Against a scratch repository and a fake gh.
# ci/build.slow.sh runs it; it needs git and jq and no network.

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "test-nodes-test.sh: $*" >&2
  exit 1
}
expect() {
  [ "$2" = "$1" ] || fail "$3: expected '$1', got '$2'"
}

platforms="$tmp/platforms.json"
cat >"$platforms" <<'EOF2'
{ "platforms": [
  { "platform": "darwin-arm64", "runner": "mac-new", "retry_runner": "mac-old" },
  { "platform": "linux-x86_64", "runner": "ubuntu" }
] }
EOF2

expect "test node darwin-arm64|mac-new|mac-old
spare test node darwin-arm64|mac-old|mac-new
test node linux-x86_64|ubuntu|" \
  "$(bash "$root/ci/test-nodes.sh" "$platforms" |
    jq -r '.[] | [.name, .runner, .retry_runner // ""] | join("|")')" "the nodes"
expect 1 "$(bash "$root/ci/test-nodes.sh" | wc -l | tr -d ' ')" "the matrix is one line, as GITHUB_OUTPUT takes it"

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid

# A gh holding one test-node run, $GH_RUN as {status, jobs} with the jobs as GitHub's API gives them, of version 0.2.0, and that
# version's prerelease.
mkdir -p "$tmp/bin"
export GH_LOG="$tmp/gh.log" GH_RUN="$tmp/run.json"
cat >"$tmp/bin/gh" <<'EOF2'
#!/usr/bin/env bash
echo "$*" >>"$GH_LOG"
args="$*"
filter=. dir=""
while [ $# -gt 0 ]; do
  case "$1" in
    --jq) filter="$2"; shift 2 ;;
    --dir) dir="$2"; shift 2 ;;
    *) shift ;;
  esac
done
case "$args" in
  "run list "*) jq -r "$filter" <<<'[{"databaseId":7,"displayTitle":"Test nodes 0.2.0"}]' ;;
  "run view 7 "*) jq -r "$filter" "$GH_RUN" ;;
  "api --paginate repos/"*"/actions/runs/7/jobs?"*) jq -r "$filter" "$GH_RUN" ;;
  "run cancel 7 "*) [ "${GH_CANCEL:-}" != fail ] ;;
  "release view "*isDraft,isPrerelease*) echo prerelease ;;
  "release view "*assets*) echo manifest.sig.json ;;
  "release download "*)
    mkdir -p "$dir"
    echo '{"version":"0.2.0"}' >"$dir/manifest.json"
    echo '{"signatures":[]}' >"$dir/manifest.sig.json"
    ;;
  "release edit "*) ;;
  *) echo "gh stub: unexpected $args" >&2; exit 1 ;;
esac
EOF2
printf '#!/usr/bin/env bash\necho "signed a"\n' >"$tmp/bin/digestif-update"
chmod 755 "$tmp/bin/gh" "$tmp/bin/digestif-update"
export PATH="$tmp/bin:$PATH" DIGESTIF_UPDATE="$tmp/bin/digestif-update"
echo '{"relay_version":""}' >"$tmp/relay.json"
export DIGESTIF_RELAY_VERSION_URL="file://$tmp/relay.json"

git init --quiet --bare --initial-branch=main "$tmp/origin.git"
repo="$tmp/repo"
git init --quiet --initial-branch=main "$repo"
git -C "$repo" remote add origin "$tmp/origin.git"
mkdir -p "$repo/ci" "$repo/release"
cp "$root/ci/release.sh" "$root/ci/release-state.sh" "$root/ci/release-paths" "$root/ci/relay-release-paths" "$repo/ci/"
cp "$platforms" "$repo/ci/platforms.json"
jq '.releases = [] | .revocations = [] | del(.recalls, .signers)' "$root/release/index.json" \
  >"$repo/release/index.json"
git -C "$repo" add --all
git -C "$repo" commit --quiet -m "the code"
git -C "$repo" tag v0.2.0
git -C "$repo" push --quiet origin HEAD:main refs/tags/v0.2.0

# A run in status $1 with the jobs after it, each `name|status|conclusion[|no|unobserved|limit|stepless]`: `no`
# is a node that says the version failed, `unobserved` one that started and saw nothing, `limit` one
# that started and hit its time limit, `stepless` one a runner took that ended before its first step
# was recorded. A job no runner took has no steps and no runner, as GitHub gives it: runner_id is null
# while it waits and 0 once it ended.
run_is() {
  local status="$1"
  shift
  printf '%s\n' "$@" | jq -R 'split("|") | {
      name: .[0], status: .[1], conclusion: .[2],
      steps: (
        if .[3] == "no" then [ { name: "the version failed on this node", conclusion: "failure" } ]
        elif .[3] == "unobserved" then
          [ { name: "the version failed on this node", conclusion: "skipped" },
            { name: "this node observed nothing", conclusion: "failure" } ]
        elif .[3] == "limit" then [ { name: "the node takes 0.2.0", conclusion: "cancelled" } ]
        elif .[2] == "success" or .[1] == "in_progress" then [ { name: "Set up job", conclusion: "success" } ]
        else [] end),
      runner_id: (
        if .[3] or .[2] == "success" or .[1] == "in_progress" then 1000013142
        elif .[1] == "completed" then 0
        else null end)
    }' | jq -s --arg status "$status" '{ status: $status, jobs: . }' >"$GH_RUN"
}
said() {
  local want="$1" code="$2" what="$3" got status=0
  got="$("$repo/ci/release.sh" test-nodes --version 0.2.0 2>"$tmp/stderr")" || status=$?
  expect "$want $code" "$got $status" "$what: $(cat "$tmp/stderr")"
}

mac="test node darwin-arm64"
spare="spare test node darwin-arm64"
linux="test node linux-x86_64|completed|success"
plan="plan|completed|success"

run_is in_progress "$plan" "$linux" "$mac|queued|" "$spare|completed|success"
said passed 0 "the spare took it while no runner took the other"
run_is in_progress "$plan" "$linux" "$mac|completed|success" "$spare|queued|"
said passed 0 "the platform's own node took it while no runner took the spare"
run_is completed "$plan" "$linux" "$mac|completed|cancelled" "$spare|completed|success"
said passed 0 "a run that ended with one node never started"
run_is in_progress "$plan" "$linux" "$mac|completed|success" "$spare|in_progress|"
said running 75 "a node that started is heard out"
run_is completed "$plan" "$linux" "$mac|completed|success" "$spare|completed|failure|no"
said failed 1 "a spare's no"
run_is in_progress "$plan" "$linux" "$mac|completed|failure|no" "$spare|queued|"
said failed 1 "a node's no while the spare waits"
run_is completed "$plan" "$linux" "$mac|completed|failure|unobserved" "$spare|completed|success"
said silent 75 "a node that started and observed nothing, beside a spare's yes"
run_is completed "$plan" "$linux" "$mac|completed|success" "$spare|completed|cancelled|limit"
said silent 75 "a spare that started and hit its limit, beside the node's yes"
run_is completed "$plan" "$linux" "$mac|completed|failure|stepless" "$spare|completed|success"
said silent 75 "a node that started and ended before its first step, beside a spare's yes"
run_is in_progress "$plan" "$linux" "$mac|completed|success" "$spare|queued||stepless"
said running 75 "a node a runner took whose first step is still to come"
run_is in_progress "$plan" "$linux" "$mac|completed|failure|unobserved" "$spare|queued|"
said running 75 "a node that observed nothing while the spare waits"
run_is in_progress "$plan" "$linux" "$mac|queued|" "$spare|queued|"
said running 75 "neither node started"
run_is in_progress "$plan" "$mac|completed|success" "$spare|completed|success"
said running 75 "two yeses of one platform are not one of the other"
run_is completed "$plan" "$linux" "$mac|completed|cancelled" "$spare|completed|cancelled"
said silent 75 "no runner took either node"
run_is in_progress "plan|in_progress|"
said running 75 "no node yet"
run_is completed "$plan" "$linux" "$mac|completed|success"
said passed 0 "a run with no spare"

# Publishing cancels a run still waiting for a runner, and leaves a completed one alone. A cancel
# that fails does not fail the publish.
publish() { "$repo/ci/release.sh" publish --version 0.2.0 2>"$tmp/stderr" || fail "publish failed: $(cat "$tmp/stderr")"; }
run_is in_progress "$plan" "$linux" "$mac|queued|" "$spare|completed|success"
expect v0.2.0 "$(GH_CANCEL=fail publish)" "publish with a cancel that fails"
grep -q 'could not cancel the test-node run 7' "$tmp/stderr" || fail "a failed cancel is not said"
: >"$GH_LOG"
expect v0.2.0 "$(publish)" "publish with a node waiting"
grep -q '^run cancel 7 ' "$GH_LOG" || fail "publish left the run waiting for a runner"
: >"$GH_LOG"
run_is completed "$plan" "$linux" "$mac|completed|success"
publish >/dev/null
if grep -q '^run cancel' "$GH_LOG"; then fail "publish cancelled a completed run"; fi

echo "test-nodes-test.sh: ok"
