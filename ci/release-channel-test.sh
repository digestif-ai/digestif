#!/usr/bin/env bash
#
# Tests what ci/release.sh writes to and reads from the channel (docs/releases.md, The channel)
# against a scratch repository whose origin is a local bare repository, with a gh that answers for a
# prerelease: `publish` lists a version in release/index.json on main by its release's urls, copies
# in the take-backs an older digestif-update wrote to the channel branch alone, lists it on the
# branch too only while no version the branch names that reads main is unrecalled and verifies under
# the channel's trust, refuses a draft's own digestif-update once every listed version is recalled,
# and trims the list to the seven newest with their recalls; `drop` deletes a prerelease no list
# names and keeps one that main or the branch lists, and of a publish and a drop that overlap only
# one goes through; `channel`
# and `feed` read main's list with the branch's take-backs; `build --changelog` writes the ledger as
# the message of an annotated tag; every commit it writes carries the release's own identity on a
# machine whose git has none. ci/build.slow.sh runs it; it needs git and jq and no network.

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "release-channel-test.sh: $*" >&2
  exit 1
}
expect() {
  local want="$1" got="$2" what="$3"
  [ "$got" = "$want" ] || fail "$what: expected '$want', got '$got'"
}

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid

# A gh that holds every version as a prerelease with its manifest and combined signatures. GH_VIEW
# makes its read of a release's state answer otherwise: `draft` or `published`, `absent` (gh's
# "release not found"), or `fail` (an error that says nothing about the release, as a rate limit or
# an outage does).
bin="$tmp/bin"
mkdir -p "$bin"
export GH_LOG="$tmp/gh.log"
cat >"$bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$GH_LOG"
case "$1 $2" in
  "release view")
    case "$*" in
      *isDraft,isPrerelease*)
        case "${GH_VIEW:-prerelease}" in
          fail) echo "HTTP 502: Bad Gateway (https://api.github.com/graphql)" >&2; exit 1 ;;
          absent) echo "release not found" >&2; exit 1 ;;
          *) echo "${GH_VIEW:-prerelease}" ;;
        esac
        ;;
      *assets*)
        [ "${GH_ASSETS:-}" != absent ] || { echo "release not found" >&2; exit 1; }
        printf '%s\n' manifest.json manifest.sig.json digestif-linux-x86_64.tar.gz \
          digestif-update-linux-x86_64 ;;
      *) exit 1 ;;
    esac
    ;;
  "release download")
    tag="$3"
    dir=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --dir) dir="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    mkdir -p "$dir"
    printf '{"format":"digestif-release-v1","version":"%s"}\n' "${tag#v}" >"$dir/manifest.json"
    printf '{"signatures":[]}\n' >"$dir/manifest.sig.json"
    ;;
  "release edit") ;;
  "release delete")
    # GH_ON_DELETE is run as the release is deleted, so a test can put a publish there.
    [ -z "${GH_ON_DELETE:-}" ] || (hook="$GH_ON_DELETE"; unset GH_ON_DELETE; "$hook") ;;
  "run list")
    # The Release run on a tag, as GH_RUNS says: `none`, `fail` (gh's own error), `running` or
    # `passed`, `publishing` (still running, its publish job passed), `cancelled` or
    # `cancelled-published`, each answered through the caller's own --jq, as gh does.
    case "${GH_RUNS:-none}" in
      fail) echo "HTTP 401: Bad credentials (https://api.github.com/repos/o/r/actions/runs)" >&2; exit 1 ;;
      none) runs='[]' ;;
      running) runs='[{"status":"in_progress","conclusion":"","url":"https://example.invalid/runs/7","databaseId":7,"attempt":1}]' ;;
      passed) runs='[{"status":"completed","conclusion":"success","url":"https://example.invalid/runs/7","databaseId":7,"attempt":1}]' ;;
      cancelled*) runs='[{"status":"completed","conclusion":"cancelled","url":"https://example.invalid/runs/7","databaseId":7,"attempt":1}]' ;;
      publishing) runs='[{"status":"in_progress","conclusion":"","url":"https://example.invalid/runs/7","databaseId":7,"attempt":1}]' ;;
    esac
    jq_filter=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --jq) jq_filter="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    jq -r "$jq_filter" <<<"$runs"
    ;;
  "run view")
    # The jobs of that run: its publish job passed, or was skipped.
    ended=skipped
    case "${GH_RUNS:-none}" in passed | publishing | cancelled-published) ended=success ;; esac
    while [ "$1" != --jq ]; do shift; done
    jq -r "$2" <<<"{\"jobs\":[{\"name\":\"plan\",\"conclusion\":\"success\"},{\"name\":\"publish\",\"conclusion\":\"$ended\"}]}"
    ;;
  *)
    echo "gh stub: unexpected $*" >&2
    exit 1
    ;;
esac
EOF
chmod 755 "$bin/gh"
export PATH="$bin:$PATH"

# A digestif-update whose verify refuses signatures a signer the channel's set left made
# (`stale-signer` in a signatures file) and accepts every other, as `publish` checks a branch hop.
cat >"$bin/digestif-update" <<'EOF'
#!/usr/bin/env bash
[ "$1" = verify ] || { echo "digestif-update stub: unexpected $*" >&2; exit 1; }
shift
for f in "$@"; do
  if [ -f "$f" ] && grep -q stale-signer "$f"; then
    echo "missing c"
    exit 1
  fi
done
echo "signed a"
EOF
chmod 755 "$bin/digestif-update"
export DIGESTIF_UPDATE="$bin/digestif-update"

# The deployed relay as `publish` reads it: 0.1.75 proxies the release GitHub marks Latest, and
# 0.1.76 renders install.sh from the release list (its tag holds relay/src/install-render.ts).
relay_version() { printf '{"relay_version":"%s"}' "$1" >"$tmp/relay-version.json"; }
export DIGESTIF_RELAY_VERSION_URL="file://$tmp/relay-version.json"
relay_version 0.1.76

git init --quiet --bare --initial-branch=main "$tmp/origin.git"
repo="$tmp/repo"
git init --quiet --initial-branch=main "$repo"
git -C "$repo" remote add origin "$tmp/origin.git"
mkdir -p "$repo/ci"
cp "$root/ci/release.sh" "$root/ci/release-state.sh" "$root/ci/release-paths" "$root/ci/relay-release-paths" "$repo/ci/"
echo '{ "platforms": [ { "platform": "linux-x86_64", "runner": "ubuntu" } ] }' >"$repo/ci/platforms.json"

# A commit on main as fetched: publish commits to main as well.
commit() {
  git -C "$repo" fetch --quiet origin main 2>/dev/null || true
  git -C "$repo" merge --quiet --ff-only FETCH_HEAD 2>/dev/null || true
  git -C "$repo" add --all
  git -C "$repo" commit --quiet --allow-empty -m "$1"
  git -C "$repo" push --quiet origin HEAD:main
}
tag() {
  git -C "$repo" tag "$1"
  git -C "$repo" push --quiet origin "refs/tags/$1"
}
# Run as a machine whose git has no identity: no global or system config and no identity in the
# environment. The commits it writes carry the release's own identity all the same. ISS-102360
release() { (
  unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL EMAIL
  "$repo/ci/release.sh" "$@" 2>>"$tmp/stderr"
); }
main_index() { git -C "$tmp/origin.git" show main:release/index.json; }
branch_index() { git -C "$tmp/origin.git" show channel:index.json; }
main_versions() { main_index | jq -r '[ .releases[].version ] | join(" ")'; }
branch_versions() { branch_index | jq -r '[ .releases[].version ] | join(" ")'; }

# A version from before the list moved to main: its tag holds no release/.
commit "the code"
tag v0.1.1

# The channel branch as an older digestif-update leaves it: 0.1.1 listed, a signer-set change and
# a revocation it wrote there alone.
branch="$tmp/branch"
git init --quiet --initial-branch=channel "$branch"
git -C "$branch" remote add origin "$tmp/origin.git"
mkdir -p "$branch/0.1.1" "$branch/signers" "$branch/revocations"
echo '{}' >"$branch/0.1.1/manifest.json"
echo '{"signatures":[]}' >"$branch/0.1.1/manifest.sig.json"
echo '{"format":"digestif-signers-v0","signers":[]}' >"$branch/signers/abc.json"
echo '{"signatures":[{"key":"ed25519:a","signature":"s1"}]}' >"$branch/signers/abc.sig.json"
echo '{"format":"digestif-revocation-v0"}' >"$branch/revocations/k.json"
echo '{"signatures":[]}' >"$branch/revocations/k.sig.json"
jq -n '{
  format: "digestif-feed-v0",
  releases: [ { version: "0.1.1", manifest: "0.1.1/manifest.json", signatures: "0.1.1/manifest.sig.json" } ],
  revocations: [ { document: "revocations/k.json", signatures: "revocations/k.sig.json" } ],
  signers: [ { document: "signers/abc.json", signatures: "signers/abc.sig.json" } ]
}' >"$branch/index.json"
branch_commit() {
  git -C "$branch" add --all
  git -C "$branch" commit --quiet -m "$1"
  git -C "$branch" push --quiet origin HEAD:channel
}
branch_commit "the channel"

# The version that reads main: its tree holds release/index.json, with no releases. The list is
# main's own with what it names taken out, since a real publish lists versions in it.
mkdir -p "$repo/release"
jq '.releases = [] | .revocations = [] | del(.recalls, .signers)' "$root/release/index.json" \
  >"$repo/release/index.json"
commit "the release list on main"
tag v0.2.0

tag relay-v0.1.75
mkdir -p "$repo/relay/src"
echo '// renders' >"$repo/relay/src/install-render.ts"
commit "the relay renders install.sh"
tag relay-v0.1.76

# While main's list names nothing, `channel` names nothing.
expect "" "$(release channel)" "an empty list"

# The first publish: main lists it by its release's urls with the branch's take-backs, and so does
# the branch, since no version it names reads main.
expect v0.2.0 "$(release publish --version 0.2.0)" "publish 0.2.0"
expect 0.2.0 "$(main_versions)" "main after 0.2.0"
expect "0.1.1 0.2.0" "$(branch_versions)" "the branch after 0.2.0"
expect "https://github.com/$tmp/origin/releases/download/v0.2.0/manifest.sig.json" \
  "$(main_index | jq -r '.releases[0].signatures')" "the list names the release's signatures"
expect signers/abc.json "$(main_index | jq -r '.signers[0].document')" "the branch's signer-set change"
expect revocations/k.json "$(main_index | jq -r '.revocations[0].document')" "the branch's revocation"
git -C "$tmp/origin.git" cat-file -e main:release/signers/abc.sig.json || fail "the signer-set change's signatures"
git -C "$tmp/origin.git" cat-file -e channel:0.2.0/manifest.sig.json || fail "the branch's copy of 0.2.0"
grep -q -- '--prerelease=false --latest=false' "$GH_LOG" || fail "publish marked a release Latest under a relay that renders"
for c in main channel; do
  expect "Digestif release <release@digestif.invalid>" \
    "$(git -C "$tmp/origin.git" log -1 --format='%an <%ae>' "$c")" "the author of $c"
  expect "Digestif release <release@digestif.invalid>" \
    "$(git -C "$tmp/origin.git" log -1 --format='%cn <%ce>' "$c")" "the committer of $c"
done
expect 0.2.0 "$(release channel)" "channel after 0.2.0"

# A second signature an older digestif-update added on the branch alone joins main's copy.
git -C "$branch" fetch --quiet origin
git -C "$branch" reset --quiet --hard origin/channel
echo '{"signatures":[{"key":"ed25519:a","signature":"s1"},{"key":"ed25519:b","signature":"s2"}]}' \
  >"$branch/signers/abc.sig.json"
branch_commit "the second signature"

commit "more code"
tag v0.2.1
# A deployed relay that proxies Latest has the version marked Latest. DIG-471
relay_version 0.1.75
release publish --version 0.2.1 >/dev/null
grep -q -- 'v0.2.1 .*--prerelease=false --latest=true' "$GH_LOG" || fail "publish left Latest behind a relay that proxies it"
expect "0.2.0 0.2.1" "$(main_versions)" "main after 0.2.1"
expect "0.1.1 0.2.0" "$(branch_versions)" "the branch after 0.2.1: it names 0.2.0, which reads main"
expect 2 "$(git -C "$tmp/origin.git" show main:release/signers/abc.sig.json | jq '.signatures | length')" \
  "both signatures of the signer-set change"

# And main alone again: the branch is left after the hop.
commit "even more code"
tag v0.2.2
# So has one whose version cannot be read.
rm "$tmp/relay-version.json"
release publish --version 0.2.2 >/dev/null
grep -q -- 'v0.2.2 .*--prerelease=false --latest=true' "$GH_LOG" || fail "publish left Latest behind an unread relay"
relay_version 0.1.76
expect "0.2.0 0.2.1 0.2.2" "$(main_versions)" "main after 0.2.2"
expect "0.1.1 0.2.0" "$(branch_versions)" "the branch is left after the hop"

# A recall of the hop version and of 0.2.1, written to the branch alone: the next publish lists on
# the branch again, and main takes the recalls of the versions it lists.
git -C "$branch" fetch --quiet origin
git -C "$branch" reset --quiet --hard origin/channel
mkdir -p "$branch/recalls"
for v in 0.2.0 0.2.1; do
  echo "{\"format\":\"digestif-recall-v0\",\"version\":\"$v\"}" >"$branch/recalls/$v.json"
  echo '{"signatures":[]}' >"$branch/recalls/$v.sig.json"
done
jq '.recalls = [ "0.2.0", "0.2.1" | { version: ., document: "recalls/\(.).json", signatures: "recalls/\(.).sig.json" } ]' \
  "$branch/index.json" >"$branch/index.json.next"
mv "$branch/index.json.next" "$branch/index.json"
branch_commit "recall the hop versions"

commit "a fix"
tag v0.2.3
release publish --version 0.2.3 >/dev/null
grep -q -- 'v0.2.3 .*--prerelease=false --latest=false' "$GH_LOG" || fail "publish marked 0.2.3 Latest under a relay that renders"
expect "0.1.1 0.2.0 0.2.3" "$(branch_versions)" "the branch after a recall of its hop version"
expect "0.2.0 0.2.1" "$(main_index | jq -r '[ .recalls[].version ] | join(" ")')" "main takes the recalls"

# Seven newest: the oldest leave the list, and their recalls with them.
for v in 0.2.4 0.2.5 0.2.6 0.2.7 0.2.8 0.2.9; do
  commit "code for $v"
  tag "v$v"
  release publish --version "$v" >/dev/null
done
expect "0.2.3 0.2.4 0.2.5 0.2.6 0.2.7 0.2.8 0.2.9" "$(main_versions)" "the seven newest"
expect 0 "$(main_index | jq '.recalls | length')" "a recall goes with its version"
git -C "$tmp/origin.git" cat-file -e main:release/recalls/0.2.0.json 2>/dev/null &&
  fail "a trimmed version's recall file stayed"
expect "0.1.1 0.2.0 0.2.3" "$(branch_versions)" "the branch names 0.2.3, which reads main"
# A trimmed recall is not brought back from the branch.
expect 0 "$(main_index | jq '.recalls | length')" "the branch's recall of a trimmed version"
expect 0.2.9 "$(release channel)" "channel names the newest"

# A publish runs again as a no-op.
release publish --version 0.2.9 >/dev/null
expect "0.2.3 0.2.4 0.2.5 0.2.6 0.2.7 0.2.8 0.2.9" "$(main_versions)" "publish again"

# The one-entry feed a test node takes 0.3.0 from: the channel's take-backs, and 0.3.0 alone.
release feed --version 0.3.0 --dir "$tmp/feed"
expect 0.3.0 "$(jq -r '[ .releases[].version ] | join(" ")' "$tmp/feed/index.json")" "the feed's one version"
expect signers/abc.json "$(jq -r '.signers[0].document' "$tmp/feed/index.json")" "the feed's signer-set chain"
[ -f "$tmp/feed/signers/abc.json" ] || fail "the feed lacks the signer-set change"

# build --changelog: the tag it mints carries the ledger, verbatim, as its message.
printf '[\n  {"version": "x"}\n]\n' >"$tmp/ledger.json"
commit "the next version"
expect v0.2.10 "$(release build --changelog "$tmp/ledger.json")" "build --changelog"
expect tag "$(git -C "$tmp/origin.git" cat-file -t refs/tags/v0.2.10)" "an annotated tag"
git -C "$tmp/origin.git" cat-file tag v0.2.10 | sed '1,/^$/d' >"$tmp/message"
cmp -s "$tmp/message" "$tmp/ledger.json" || fail "the tag's message is not the ledger verbatim: $(cat "$tmp/message")"
echo '{}' >"$tmp/not-a-ledger.json"
commit "another"
if release build --changelog "$tmp/not-a-ledger.json" >/dev/null; then
  fail "build took a ledger that is not an array"
fi

# The one read of a release's state: each answer gh gives, and a failed read that is no answer.
for state in draft prerelease published absent; do
  expect "$state" "$(GH_VIEW=$state "$repo/ci/release-state.sh" v0.2.9 2>/dev/null)" "release-state.sh $state"
done
if out="$(GH_VIEW=fail "$repo/ci/release-state.sh" v0.2.9 2>/dev/null)"; then
  fail "release-state.sh answered '$out' for a read that failed"
fi
expect "" "${out:-}" "release-state.sh prints nothing for a read that failed"

# A failed read stops every verb that reads a release's state, and none of them writes: publish
# lists nothing, candidate edits nothing, signatures does not answer gone or published, and drop
# deletes nothing.
before="$(git -C "$tmp/origin.git" rev-parse main channel)"
: >"$GH_LOG"
: >"$tmp/stderr"
for verb in publish candidate signatures drop; do
  if out="$(GH_VIEW=fail release "$verb" --version 0.2.9)"; then
    fail "$verb went on after a failed read of the release, printing '$out'"
  fi
done
expect "$before" "$(git -C "$tmp/origin.git" rev-parse main channel)" "a failed read writes nothing"
if grep -E '^release (edit|upload|delete|delete-asset)|^workflow run' "$GH_LOG"; then
  fail "a failed read went on to write the release"
fi
[ "$(grep -c 'could not read the release v0.2.9' "$tmp/stderr")" -ge 4 ] ||
  fail "a failed read is not said: $(cat "$tmp/stderr")"
# A release that is not there is still told apart from one that cannot be read.
expect gone "$(GH_VIEW=absent release signatures --version 0.2.9)" "signatures of an absent release"
if GH_VIEW=absent release publish --version 0.2.9 >/dev/null; then
  fail "publish went on for an absent release"
fi
grep -q 'the release v0.2.9 is gone' "$tmp/stderr" || fail "publish does not say the release is gone"

# build waits for the Release run on its tag (ISS-214533). A read of the runs that fails is said,
# with gh's own words, and is never "no Release run yet"; the deadline's failure names it. With no
# wait the deadline is the first poll, so nothing here sleeps.
build_wait() {
  : >"$tmp/stderr"
  GH_ASSETS=absent GH_RUNS="$1" DIGESTIF_RELEASE_WAIT_MINUTES=0 release build --version 0.2.10 >/dev/null
}
if build_wait fail; then fail "build went on with the Release runs unreadable"; fi
grep -q 'could not read the Release runs on v0.2.10: HTTP 401: Bad credentials' "$tmp/stderr" ||
  fail "a failed read of the runs is not said: $(cat "$tmp/stderr")"
grep -q 'no Release run on v0.2.10 yet' "$tmp/stderr" &&
  fail "a failed read of the runs is said as no run yet: $(cat "$tmp/stderr")"
grep -q 'could not be read for 0 minutes; gh said: HTTP 401: Bad credentials' "$tmp/stderr" ||
  fail "the deadline does not name the failed read: $(cat "$tmp/stderr")"
if build_wait none; then fail "build went on with no Release run"; fi
grep -q 'no Release run on v0.2.10 yet' "$tmp/stderr" || fail "no run is not said: $(cat "$tmp/stderr")"
grep -q 'did not finish in 0 minutes' "$tmp/stderr" || fail "the deadline is not said: $(cat "$tmp/stderr")"
# A run in progress keeps its fields in place, though its conclusion is empty.
if build_wait running; then fail "build went on with the Release run in progress"; fi
grep -q 'the Release run on v0.2.10 is in_progress: https://example.invalid/runs/7' "$tmp/stderr" ||
  fail "a run in progress is misread: $(cat "$tmp/stderr")"
# A run that passed ends the wait; the release this stub serves is still absent, which build says.
if build_wait passed; then fail "build went on with the release lacking its assets"; fi
grep -q 'the Release run on v0.2.10 passed: https://example.invalid/runs/7' "$tmp/stderr" ||
  fail "a passed run is not said: $(cat "$tmp/stderr")"
grep -q 'the release v0.2.10 lacks' "$tmp/stderr" || fail "the absent release is not said: $(cat "$tmp/stderr")"
# The publish job having passed is what says the version is built: not the run, which concludes
# `cancelled` when it ended the slower of two pools' jobs, nor whether another job still runs.
for runs in cancelled-published publishing; do
  if build_wait "$runs"; then fail "build passed with no release"; fi
  grep -q 'the Release run on v0.2.10 passed: https://example.invalid/runs/7' "$tmp/stderr" ||
    fail "a run that published ($runs) is not passed: $(cat "$tmp/stderr")"
done
if build_wait cancelled; then fail "build went on with a run that did not publish"; fi
grep -q 'ended cancelled without publishing' "$tmp/stderr" ||
  fail "a run that did not publish is not said: $(cat "$tmp/stderr")"
# build --wait gives up on a run still going with exit 75, says a run that ended as ever, and
# build-state then answers where the run stands, writing nothing (ISS-463296).
build_bounded() {
  : >"$tmp/stderr"
  local code=0
  GH_ASSETS=absent GH_RUNS="$1" release build --version 0.2.10 --wait 0 >/dev/null || code=$?
  echo "$code"
}
expect 75 "$(build_bounded running)" "build --wait 0 with the run in progress"
grep -q 'has not ended after 0 minutes' "$tmp/stderr" || fail "the bound is not said: $(cat "$tmp/stderr")"
expect 75 "$(build_bounded none)" "build --wait 0 with no run yet"
expect 1 "$(build_bounded cancelled)" "build --wait 0 with a run that did not publish"
expect 2 "$(release build --version 0.2.10 --wait soon >/dev/null || echo $?)" "a --wait that is not minutes"
for answer in none:building running:building publishing:built passed:built cancelled-published:built cancelled:failed; do
  expect "${answer#*:}" "$(GH_RUNS="${answer%:*}" release build-state --version 0.2.10)" "build-state of ${answer%:*}"
done
if out="$(GH_RUNS=fail release build-state --version 0.2.10)"; then
  fail "build-state answered '$out' with the Release runs unreadable"
fi
# A read that keeps failing ends the wait long before the deadline, in gh's words, and the gh and
# repository it read with are said first (ISS-215089). The limit is one poll, so nothing sleeps.
: >"$tmp/stderr"
if GH_ASSETS=absent GH_RUNS=fail DIGESTIF_RELEASE_WAIT_MINUTES=60 DIGESTIF_RELEASE_READ_FAILURES=1 \
  release build --version 0.2.10 >/dev/null; then
  fail "build went on with the Release runs unreadable"
fi
grep -q 'could not be read on 1 polls in a row; gh said: HTTP 401: Bad credentials' "$tmp/stderr" ||
  fail "a read that keeps failing does not end the wait: $(cat "$tmp/stderr")"
grep -q "reading the Release runs of .* with $bin/gh" "$tmp/stderr" ||
  fail "the gh the runs are read with is not said: $(cat "$tmp/stderr")"

# A signer-set change the branch's hop was not signed under: a node reading the branch adopts the
# change before it judges the hop, so the hop takes it nowhere, and the next publish lists on the
# branch again; once that version is there, the branch is left again. DIG-695
git -C "$branch" fetch --quiet origin
git -C "$branch" reset --quiet --hard origin/channel
echo '{"signatures":[{"key":"stale-signer","signature":"s"}]}' >"$branch/0.2.3/manifest.sig.json"
branch_commit "0.2.3 signed by a set the channel left"
commit "code for 0.2.11"
tag v0.2.11
release publish --version 0.2.11 >/dev/null
expect "0.1.1 0.2.0 0.2.3 0.2.11" "$(branch_versions)" "the branch after its hop no longer verifies"
commit "code for 0.2.12"
tag v0.2.12
release publish --version 0.2.12 >/dev/null
expect "0.1.1 0.2.0 0.2.3 0.2.11" "$(branch_versions)" "the branch is left after a hop that verifies"

# Every listed version recalled: no signed digestif-update is left to check a draft with, and the
# draft's own is never run, though DIGESTIF_UPDATE still names one. DIG-695
commit "nothing"
jq '.recalls = [ .releases[].version | { version: ., document: "recalls/\(.).json", signatures: "recalls/\(.).sig.json" } ]' \
  "$repo/release/index.json" >"$repo/release/index.json.next"
mv "$repo/release/index.json.next" "$repo/release/index.json"
commit "recall every listed version"
tag v0.2.13
: >"$GH_LOG"
: >"$tmp/stderr"
if out="$(DIGESTIF_UPDATE='' GH_VIEW=draft release signatures --version 0.2.13)"; then
  fail "signatures went on with every listed version recalled, printing '$out'"
fi
grep -q 'every version the release list names is recalled' "$tmp/stderr" ||
  fail "the exhausted list is not said: $(cat "$tmp/stderr")"
if grep -q 'digestif-update-' "$GH_LOG"; then
  fail "a digestif-update was downloaded with every listed version recalled: $(cat "$GH_LOG")"
fi
expect waiting "$(GH_VIEW=draft release signatures --version 0.2.13)" "signatures with DIGESTIF_UPDATE named"

# drop deletes a prerelease no list names, and keeps one main or the branch lists: a publish that
# stopped before it cleared the prerelease flag leaves one listed. ISS-530290
drop() {
  : >"$GH_LOG"
  : >"$tmp/stderr"
  release drop --version "$1"
}
deleted() { grep '^release delete' "$GH_LOG" | cut -d ' ' -f 3 || true; }
drop 0.2.10 || fail "drop of an unlisted prerelease: $(cat "$tmp/stderr")"
expect v0.2.10 "$(deleted)" "drop deletes a prerelease no list names"
drop 0.2.12 || fail "drop of a version main lists: $(cat "$tmp/stderr")"
expect "" "$(deleted)" "drop keeps a prerelease main lists"
grep -q "v0.2.12 is a prerelease release that main's release/index.json lists, which only a recall undoes" \
  "$tmp/stderr" || fail "drop does not say main lists it: $(cat "$tmp/stderr")"
drop 0.1.1 || fail "drop of a version the branch lists: $(cat "$tmp/stderr")"
expect "" "$(deleted)" "drop keeps a prerelease the branch alone lists"
grep -q "the channel branch's index.json lists, which only a recall undoes" "$tmp/stderr" ||
  fail "drop does not say the branch lists it: $(cat "$tmp/stderr")"

# A publish that overlaps a drop. Once the drop has the version's claim, a publish running before the
# release is gone lists nothing; once a publish has it, a drop that read the lists before deletes
# nothing. ISS-530423
commit "code for 0.2.14"
tag v0.2.14
cat >"$tmp/publish-during-drop" <<EOF
#!/usr/bin/env bash
code=0
"$repo/ci/release.sh" publish --version 0.2.14 >/dev/null 2>"$tmp/overlap.err" || code=\$?
echo "\$code" >"$tmp/overlap.code"
EOF
chmod 755 "$tmp/publish-during-drop"
GH_ON_DELETE="$tmp/publish-during-drop" drop 0.2.14 || fail "drop beside a publish: $(cat "$tmp/stderr")"
expect v0.2.14 "$(deleted)" "the drop that has the claim deletes the release"
expect false "$(main_index | jq 'any(.releases[]; .version == "0.2.14")')" "main lists no version a drop has"
expect 1 "$(cat "$tmp/overlap.code")" "a publish of a version a drop has"
grep -q 'v0.2.14 was dropped, so it is not listed' "$tmp/overlap.err" ||
  fail "publish does not say the version was dropped: $(cat "$tmp/overlap.err")"
drop 0.2.14 || fail "a drop run again: $(cat "$tmp/stderr")"
expect v0.2.14 "$(deleted)" "a drop run again finishes the delete"

commit "code for 0.2.15"
tag v0.2.15
release publish --version 0.2.15 >/dev/null || fail "publish of 0.2.15: $(cat "$tmp/stderr")"
expect "$(git -C "$tmp/origin.git" log -1 --format=%H --grep='^Publish 0.2.15$' main)" \
  "$(git -C "$tmp/origin.git" rev-parse refs/release-claims/v0.2.15)" "a publish claims its version"
# The lists as a drop that read them before that publish saw them.
commit "nothing"
jq '.releases |= map(select(.version != "0.2.15"))' "$repo/release/index.json" >"$repo/release/index.json.next"
mv "$repo/release/index.json.next" "$repo/release/index.json"
commit "the list before 0.2.15"
drop 0.2.15 || fail "drop of a version a publish has: $(cat "$tmp/stderr")"
expect "" "$(deleted)" "drop keeps a release a publish has"
grep -q 'a publish of v0.2.15 has listed it' "$tmp/stderr" ||
  fail "drop does not say a publish has it: $(cat "$tmp/stderr")"
# A publish run again keeps the claim it has.
release publish --version 0.2.15 >/dev/null || fail "publish of 0.2.15 again: $(cat "$tmp/stderr")"
expect true "$(main_index | jq 'any(.releases[]; .version == "0.2.15")')" "a publish run again lists its version"

# A list that cannot be read is never "not listed": the branch's, then main's.
unreadable_drop() {
  local code=0
  drop 0.2.10 || code=$?
  expect 75 "$code" "drop with $1 unreadable"
  expect "" "$(deleted)" "drop deletes nothing with $1 unreadable"
  grep -q 'could not read the release list' "$tmp/stderr" ||
    fail "drop does not say $1 could not be read: $(cat "$tmp/stderr")"
}
git -C "$branch" fetch --quiet origin
git -C "$branch" reset --quiet --hard origin/channel
cp "$branch/index.json" "$tmp/branch-index.json"
: >"$branch/index.json"
branch_commit "an empty list"
unreadable_drop "the branch's list"
cp "$tmp/branch-index.json" "$branch/index.json"
branch_commit "the list again"
commit "nothing"
echo '{}' >"$repo/release/index.json"
commit "a list with no releases"
unreadable_drop "main's list"

echo "release-channel-test.sh: ok"
