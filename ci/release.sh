#!/usr/bin/env bash
#
# Digestif's release command (docs/releases.md, Cutting a release): the verbs a rollout runs, in
# order, against origin as fetched now, never this working tree. A version is a tag of main,
# v<MAJOR.MINOR.PATCH>, and pushing it starts the Release workflow (.github/workflows/release.yml).
#
#   ci/release.sh build [--version X.Y.Z] [--sha COMMIT] [--changelog FILE] [--wait MINUTES]
#       Without --version: tag origin/main with the next version after the newest release tag
#       (0.1.0 when there is none; no component passes 99, so x.y.99 is followed by x.(y+1).0)
#       and push the tag; a tip already tagged is that version. With
#       --changelog, the tag it mints is annotated and its message is FILE, kept verbatim: the
#       version's What's new ledger (a JSON array of releases, ci/changelog.sh), which the Release
#       run on the tag reads. With --version: the tag v<X.Y.Z>, which a person pushed, and which
#       this never mints. Then wait
#       for the Release run on the tag and succeed once the draft release holds every platform's
#       archive and digestif-update and the manifest, each archive having passed stage-test. A
#       version already built is success with nothing to do. --sha names the commit the caller
#       judged: a run whose origin/main is any other commit exits 75 having tagged nothing.
#       --wait bounds the wait for the Release run: one still going after MINUTES exits 75, and
#       `build-state` says when it ended.
#   ci/release.sh build-state --version X.Y.Z
#       Read-only. How the Release run on the tag stands: prints `built` when it published the draft,
#       `failed` when it ended without publishing and is not retried, and `building` otherwise, a run
#       still to come and a retry still to start included. Exits 0 whichever it prints.
#   ci/release.sh changed [--sha COMMIT]
#       Read-only. Prints `changed` when a path in ci/release-paths differs between the newest
#       release tag and origin/main (or COMMIT), else `unchanged`, and exits 0 either way; the
#       paths that moved go to stderr. No release tag yet is `changed`.
#   ci/release.sh signatures --version X.Y.Z
#       Read-only. Prints `complete` when the draft release v<X.Y.Z> carries a valid signature of
#       every signer, `waiting` when it does not (the missing signers go to stderr), `gone` when the
#       draft was deleted (a signer dropped it), and `published` when it is no longer a draft. The
#       signatures are checked by the digestif-update the newest published release holds for this
#       machine's platform (`digestif-update verify`), the draft's own copy only before any version
#       is published; every node checks them again with the code it runs.
#   ci/release.sh candidate --version X.Y.Z
#       Verify both signatures again with that same digestif-update (DIGESTIF_UPDATE names
#       another), upload the combined manifest.sig.json (every signer's signature that verified)
#       to the release beside the per-signer files, publish the GitHub release as a prerelease
#       that is not Latest, and dispatch main's Release workflow with the version as its
#       candidate, which starts the test nodes. Run again, it dispatches again. Exits 75, writing
#       nothing, while a signer has not signed.
#   ci/release.sh feed --version X.Y.Z --dir DIR
#       Read-only. Lay out in DIR the one-entry feed a test node takes the version from: the
#       channel as channel_read leaves it (main's release/ with every take-back the branch holds
#       that main lacks), its release list replaced by the version alone, named by the https urls
#       of its release's manifest.json and manifest.sig.json.
#   ci/release.sh test-nodes --version X.Y.Z
#       Read-only. What the newest test-node run of the version says (docs/releases.md, Test nodes):
#       prints `passed` when a node of every platform took it, and every node that started did, and
#       exits 0, `failed` when one says the version is bad and exits 1, and `running` or `silent` and
#       exits 75 otherwise. `silent` says nothing about the version; running candidate again restarts
#       the nodes.
#   ci/release.sh publish --version X.Y.Z
#       Once every test node passed: one commit on main lists the version in release/index.json,
#       trims the list to the seven newest plus the newest unrecalled, and copies in every
#       take-back the branch holds that main lacks. The channel branch lists it too only while no
#       version the branch names that reads main is unrecalled. Then the GitHub release stops being
#       a prerelease. It is marked Latest only while the deployed relay answers install.sh from the
#       Latest mark (relay_reads_latest); no reader chooses a version by it otherwise, since the
#       release list is the one record of what is published. Last, a test-node run of the version
#       still waiting for a runner is cancelled.
#   ci/release.sh channel [--version X.Y.Z]
#       Read-only, what a member's node reads off release/ on main as origin holds it now.
#       Without --version: prints the newest version the list names, and nothing before the
#       first. With --version: prints `listed` and exits 0 when the list names it, its manifest
#       and signatures verify with the digestif-update of the newest other listed version, and every
#       archive fetches over https at its manifest's size and sha256; prints `absent` and exits 1
#       when it does not; exits 75 when the channel or an archive could not be read.
#   ci/release.sh relay-publish --version X.Y.Z
#       Publish the relay release relay-v<X.Y.Z> once every signer signed it (docs/releases.md,
#       Publishing a relay release), with the digestif-update the newest published node release
#       holds for this machine (DIGESTIF_UPDATE names another): check the signatures as a node
#       does, upload the combined manifest.sig.json to the release, publish it (never Latest), and
#       announce it on the circle through this machine's
#       node, or print the line that does from a machine running one. `sign --next` runs the same
#       steps itself when its signature completes the signer set. Runs on a signer's machine, never
#       in CI: the announcement needs a device key. Exits 75, having published nothing, while a
#       signer has not signed, and 75 when the announcement is held because a relay does not know
#       relay_release yet (the one line it prints says what to run again).
#   ci/release.sh drop --version X.Y.Z
#       Delete the release while it is a draft or a prerelease that no release list names (the tag
#       stays): what a superseded or canceled rollout, and a test node's no, leave behind. A
#       published version, which only a recall undoes, is left as it is, and so is one that
#       release/index.json on main or the channel branch lists, whatever GitHub marks it: a publish
#       lists a version before it clears the prerelease flag. So is an absent one. All succeed.
#       A version is published or dropped, never both: whichever of the two makes the version's
#       claim (claim_ref) on origin first has it, so a publish running at the same time either keeps
#       the release or lists nothing.
#       Exits 75, deleting nothing, when either list or the claim could not be read.
#
# The relay line (docs/releases.md, Relay releases) is tagged relay-v<MAJOR.MINOR.PATCH> and never
# names a node version; pushing a relay tag starts the Relay release workflow
# (.github/workflows/relay-release.yml), which leaves a draft release that is never Latest.
#
#   ci/release.sh relay changed [--sha COMMIT]
#       Read-only. Prints `changed` when a path in ci/relay-release-paths differs between the
#       newest relay-v* tag and origin/main (or COMMIT), else `unchanged`, and exits 0 either way;
#       the paths that moved go to stderr. Of relay/wrangler.jsonc only the top level counts, not
#       its "env" object. No relay tag yet is `changed`.
#   ci/release.sh relay tag [--sha COMMIT]
#       What the rollout's job for a commit on main runs after preflight, beside `changed`: when
#       `relay changed` answers changed, tag
#       origin/main with the next version after the newest relay tag (relay-v0.1.0 when there is
#       none; x.y.99 is followed by x.(y+1).0, as for build),
#       push it and print it; a tip already relay-tagged prints that tag; otherwise print
#       `unchanged` and tag nothing. --sha as for build: exits 75 when origin/main is another commit.
#       When the order between relay releases (`relay order`) holds origin/main back, tags and pushes
#       the newest commit before it the order allows, if one moved a relay release path, and exits 3
#       saying what the rest waits for, so the job asks again.
#   ci/release.sh relay order [--at COMMIT]
#       Read-only. Whether a relay release of COMMIT (default HEAD) keeps the order between relay
#       releases (docs/releases.md): every commit its ci/relay-release-order says it needs is served
#       by every relay, and a Durable Object migration step no relay has applied is alone in it.
#       Exits 0 when it does, 3 naming what it waits for, what it must be released without or the
#       relay that did not answer, 1 when the file cannot be read as entries.
#
# Exits 0 on success, 1 on a failure, 2 on a usage error, 3 when the order between relay releases
# holds a relay release, and 75 when main moved under --sha, a candidate or a relay release is not
# signed yet, a relay release's announcement is held, the test nodes have not said yes or no, the
# Release run outlasted --wait, or the channel could not be read. Needs git, jq, curl and an
# authenticated gh with write access to the repository.

set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
wait_minutes="${DIGESTIF_RELEASE_WAIT_MINUTES:-60}"
poll_seconds=60
# A read of the Release runs that fails this many polls in a row ends the wait (ISS-215089): a gh that
# cannot read the runs at all is not a run still to come, and an hour of polling only hides it.
read_failure_limit="${DIGESTIF_RELEASE_READ_FAILURES:-5}"
relay_version_url="${DIGESTIF_RELAY_VERSION_URL:-https://dinners.digestif.io/v0/version}"

die() {
  echo "release.sh: $*" >&2
  exit 1
}
usage() {
  sed -n '2,122p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

valid_version() {
  [[ "$1" =~ ^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})$ ]]
}

# The newest tag `git tag` lists for the arguments after $1 whose name past the prefix $1 is a
# valid version, or nothing. The whole list is read before the first is taken: a producer piped
# into a reader that stops at its line (`| head -1`) has the rest of the list left to write, and
# under pipefail that write fails the pipeline once the list outgrows the pipe. ISS-47745
newest_tag() {
  local prefix="$1" tags t
  shift
  tags="$(git -C "$root" tag --list "$@" --sort=-v:refname)" || return 1
  while IFS= read -r t; do
    if valid_version "${t#"$prefix"}"; then
      echo "$t"
      return
    fi
  done <<<"$tags"
}

# The newest release tag, and the newest release tag on a commit.
newest_release_tag() { newest_tag v 'v[0-9]*'; }
newest_release_tag_at() { newest_tag v --points-at "$1" 'v[0-9]*'; }

# The version after $1 (MAJOR.MINOR.PATCH), or 0.1.0 when $1 is empty, each component kept under
# 100: a patch at 100 or more carries into the minor (patch 0), a minor at 100 or more into the
# major, so x.y.99 is followed by x.(y+1).0 and 0.99.99 by 1.0.0. A version already past 99 (the
# relay-v0.1.100 cut before this rule) carries the same way: 0.1.100 is followed by 0.2.0. The
# rule platform keeps for every other application (RolloutEpics.nextVersion). DIG-605
next_version() {
  local major minor patch
  if [ -z "$1" ]; then
    echo 0.1.0
    return
  fi
  IFS=. read -r major minor patch <<<"$1"
  patch=$((patch + 1))
  if [ "$patch" -ge 100 ]; then
    minor=$((minor + 1))
    patch=0
  fi
  if [ "$minor" -ge 100 ]; then
    major=$((major + 1))
    minor=0
    patch=0
  fi
  echo "$major.$minor.$patch"
}

next_patch() {
  local newest
  newest="$(newest_release_tag)"
  next_version "${newest#v}"
}

fetch() {
  git -C "$root" fetch --quiet --force --tags origin main
}

# Pushes the tag $1 this checkout holds, of the commit $2. A push that answers an error is read back
# before it counts as failed: a code host can create the tag and still answer a 500, and the run that
# reports it failed then leaves a release nobody retries. Origin holding $1 on $2 is the push made;
# anything else (the tag absent, on another commit, or origin unreadable) is the failure. DIG-508
push_tag() {
  local tag="$1" commit at
  commit="$(git -C "$root" rev-parse "$2^{commit}")"
  git -C "$root" push --quiet origin "refs/tags/$tag" && return 0
  at="$(remote_tag_commit "$tag")" || return 1
  [ "$at" = "$commit" ] || return 1
  echo "release.sh: the push of $tag answered an error, but origin holds $tag on $commit, so it is made" >&2
}

# The commit origin's tag $1 names, empty when origin has no such tag; fails when origin cannot be
# read. An annotated tag answers the commit it peels to.
remote_tag_commit() {
  local refs
  refs="$(git -C "$root" ls-remote origin "refs/tags/$1" "refs/tags/$1^{}")" || return 1
  awk -v t="refs/tags/$1" '$2 == t "^{}" { peeled = $1 } $2 == t { plain = $1 }
    END { print (peeled != "" ? peeled : plain) }' <<<"$refs"
}

# origin/main as fetched, or exit 75 when the caller judged another commit.
target_commit() {
  local sha expected="$1"
  sha="$(git -C "$root" rev-parse refs/remotes/origin/main)"
  if [ -n "$expected" ] && [[ "$sha" != "$expected"* || ${#expected} -lt 7 ]]; then
    echo "release.sh: origin/main is $sha, not $expected; main moved, so nothing is tagged" >&2
    exit 75
  fi
  echo "$sha"
}

# ci/release-paths at a commit, one pathspec per line.
release_paths_at() {
  git -C "$root" show "$1:ci/release-paths" | grep -v -e '^#' -e '^[[:space:]]*$'
}

repo() {
  git -C "$root" remote get-url origin | sed -E 's#^.*github\.com[:/]##; s#\.git$##'
}

cmd_changed() {
  local sha="" target newest specs=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --sha) [ $# -ge 2 ] || usage; sha="$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  fetch
  target="$(target_commit "$sha")"
  newest="$(newest_release_tag)"
  if [ -z "$newest" ]; then
    echo "release.sh: no release tag yet" >&2
    echo changed
    return
  fi
  if ! git -C "$root" cat-file -e "$target:ci/release-paths" 2>/dev/null; then
    echo "release.sh: $target has no ci/release-paths" >&2
    echo changed
    return
  fi
  while IFS= read -r line; do specs+=("$line"); done < <(release_paths_at "$target")
  [ "${#specs[@]}" -gt 0 ] || die "ci/release-paths at $target names no path"
  local moved
  moved="$(git -C "$root" diff --name-only "$newest" "$target" -- "${specs[@]}")"
  if [ -n "$moved" ]; then
    echo "release.sh: since $newest: $(printf '%s' "$moved" | tr '\n' ' ')" >&2
    echo changed
  else
    echo "release.sh: nothing a member runs moved since $newest" >&2
    echo unchanged
  fi
}

# Every file the draft release must hold for the version: each platform's archive and
# digestif-update, and the manifest.
expected_assets() {
  local p
  git -C "$root" show "$1:ci/platforms.json" | jq -r '.platforms[].platform' | while IFS= read -r p; do
    echo "digestif-$p.tar.gz"
    echo "digestif-update-$p"
  done
  echo manifest.json
}

# Empty when the release holds every expected asset, else what it lacks (or that it is absent).
missing_assets() {
  local tag="$1" have
  have="$(gh release view "$tag" --repo "$(repo)" --json assets --jq '.assets[].name' 2>/dev/null)" || {
    echo "the release $tag"
    return
  }
  expected_assets "$tag" | while IFS= read -r a; do
    grep -qxF "$a" <<<"$have" || echo "$a"
  done
}

# The newest Release run on the tag $1 as `status|conclusion|url|id|attempt|publish`, the last being how
# its publish job ended; nothing when there is no run. Fails, in gh's words, when gh could not read it.
read_release_run() {
  local line id published
  line="$(gh run list --repo "$(repo)" --workflow release.yml --event push --branch "$1" \
    --limit 1 --json status,conclusion,url,databaseId,attempt \
    --jq '.[] | [.status, .conclusion, .url, .databaseId, .attempt] | map(tostring) | join("|")')" || return 1
  [ -n "$line" ] || return 0
  id="$(cut -d'|' -f4 <<<"$line")"
  published="$(gh run view "$id" --repo "$(repo)" --json jobs \
    --jq '[ .jobs[] | select(.name == "publish") | .conclusion ] | first // ""')" || return 1
  echo "$line|$published"
}

# How the run $1, a line of read_release_run, stands: built, failed, retrying or building.
run_state() {
  local status conclusion url id attempt published verdict
  IFS='|' read -r status conclusion url id attempt published <<<"$1"
  if [ "$published" = success ]; then
    echo built
    return
  fi
  if [ "$status" != completed ]; then
    echo building
    return
  fi
  if [[ "$conclusion" = failure || "$conclusion" = cancelled ]]; then
    verdict="$(bash "$root/ci/release-retry.sh" decide "$(repo)" "$id" "$attempt" 2>/dev/null || true)"
    if [ "${verdict%%:*}" = retry ]; then
      echo retrying
      return
    fi
  fi
  echo failed
}

cmd_build_state() {
  local version line state
  version="$(version_option "$@")"
  line="$(read_release_run "v$version")" || die "could not read the Release runs on v$version"
  if [ -z "$line" ]; then
    echo building
    return
  fi
  state="$(run_state "$line")"
  [ "$state" != retrying ] || state=building
  echo "$state"
}

# Waits for the Release workflow's run on the tag $1; fails unless it publishes, and exits 75 when $2,
# the minutes `--wait` gave, is not empty and the run outlasts it. The version is built
# once the run's publish job passed, whatever the run says: one that ended the slower of two pools'
# jobs concludes `cancelled` or `failure` (docs/releases.md, Two pools at once). A failed attempt that
# .github/workflows/release-retry.yml re-runs (ci/release-retry.sh: every failure a job no hosted
# runner took) is waited through, since the run goes on under its next attempt.
#
# A read of the runs that FAILS is not "no run yet" (ISS-214533): gh's own error is printed on each
# poll, and the deadline's failure names the last one, so a release that cannot read GitHub says why
# instead of waiting out the hour in silence. The fields are joined with `|`, not a tab: bash's read
# collapses adjacent tabs, so an empty conclusion (a run in progress) shifted the url into its place.
#
# The gh it reads with and the repository it names are said once before the first poll, and a read
# that fails $read_failure_limit polls in a row ends the wait with gh's words (ISS-215089): v0.3.20
# and v0.3.21 waited out the hour on runners whose gh could not read the runs at all.
wait_for_run() {
  local tag="$1" bound="$2" deadline line state status conclusion url id attempt published errors gh_version last_error="" failures=0
  deadline=$((SECONDS + ${bound:-$wait_minutes} * 60))
  errors="$(mktemp "${TMPDIR:-/tmp}/release-runs.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -f '$errors'" RETURN
  gh_version="$(gh --version 2>/dev/null || true)"
  echo "release.sh: reading the Release runs of $(repo) with $(command -v gh || echo 'no gh on PATH') (${gh_version%%$'\n'*})" >&2
  while :; do
    if line="$(read_release_run "$tag" 2>"$errors")"; then
      last_error=""
      failures=0
    else
      last_error="$(tr '\n' ' ' <"$errors" | sed 's/  */ /g; s/ $//')"
      failures=$((failures + 1))
      echo "release.sh: could not read the Release runs on $tag: ${last_error:-gh exited without saying why}" >&2
      [ "$failures" -lt "$read_failure_limit" ] ||
        die "the Release runs on $tag could not be read on $failures polls in a row; gh said: ${last_error:-nothing}"
      line=""
    fi
    if [ -n "$line" ]; then
      IFS='|' read -r status conclusion url id attempt published <<<"$line"
      state="$(run_state "$line")"
      case "$state" in
        built)
          echo "release.sh: the Release run on $tag passed: $url" >&2
          return
          ;;
        failed) die "the Release run on $tag ended $conclusion without publishing: $url" ;;
        retrying) echo "release.sh: attempt $attempt of the Release run on $tag found no runner; waiting for the retry: $url" >&2 ;;
        *) echo "release.sh: the Release run on $tag is $status: $url" >&2 ;;
      esac
    elif [ -z "$last_error" ]; then
      echo "release.sh: no Release run on $tag yet" >&2
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      if [ -n "$bound" ]; then
        echo "release.sh: the Release run on $tag has not ended after $bound minutes" >&2
        exit 75
      fi
      [ -z "$last_error" ] ||
        die "the Release runs on $tag could not be read for $wait_minutes minutes; gh said: $last_error"
      die "the Release run on $tag did not finish in $wait_minutes minutes"
    fi
    sleep "$poll_seconds"
  done
}

cmd_build() {
  local version="" sha="" changelog="" wait="" target tag existing
  while [ $# -gt 0 ]; do
    case "$1" in
      --version) [ $# -ge 2 ] || usage; version="${2#v}"; shift 2 ;;
      --sha) [ $# -ge 2 ] || usage; sha="$2"; shift 2 ;;
      --changelog) [ $# -ge 2 ] || usage; changelog="$2"; shift 2 ;;
      --wait) [ $# -ge 2 ] && [[ "$2" =~ ^(0|[1-9][0-9]{0,3})$ ]] || usage; wait="$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  if [ -n "$changelog" ]; then
    [ -f "$changelog" ] || die "no file $changelog"
    jq -e 'type == "array"' "$changelog" >/dev/null 2>&1 ||
      die "$changelog is not a JSON array of releases"
  fi
  fetch
  if [ -n "$version" ]; then
    valid_version "$version" || die "$version is not MAJOR.MINOR.PATCH"
    tag="v$version"
    git -C "$root" rev-parse --verify --quiet "refs/tags/$tag" >/dev/null ||
      die "there is no tag $tag; push it first, since --version builds a tag and mints none"
    git -C "$root" merge-base --is-ancestor "refs/tags/$tag" refs/remotes/origin/main ||
      die "$tag is not a commit of main"
    [ -z "$changelog" ] || echo "release.sh: $tag was pushed by a person, so --changelog is not written" >&2
  else
    target="$(target_commit "$sha")"
    existing="$(newest_release_tag_at "$target")"
    if [ -n "$existing" ]; then
      tag="$existing"
      echo "release.sh: origin/main $target is already $tag" >&2
    else
      tag="v$(next_patch)"
      if [ -n "$changelog" ]; then
        # The ledger rides in the tag it describes, written in the push that starts the run.
        git "${release_identity[@]}" -C "$root" tag --annotate --cleanup=verbatim \
          --file "$changelog" "$tag" "$target"
      else
        git -C "$root" tag "$tag" "$target"
      fi
      push_tag "$tag" "$target" || {
        git -C "$root" tag -d "$tag" >/dev/null
        die "could not push $tag"
      }
      echo "release.sh: tagged origin/main $target as $tag" >&2
    fi
  fi

  if [ -z "$(missing_assets "$tag")" ]; then
    echo "release.sh: $tag is already built" >&2
  else
    wait_for_run "$tag" "$wait"
    local missing
    missing="$(missing_assets "$tag")"
    [ -z "$missing" ] || die "the release $tag lacks: $(printf '%s' "$missing" | tr '\n' ' ')"
  fi
  echo "$tag"
}

cmd_signatures() {
  local version="" tag state dir tool out code
  while [ $# -gt 0 ]; do
    case "$1" in
      --version) [ $# -ge 2 ] || usage; version="${2#v}"; shift 2 ;;
      *) usage ;;
    esac
  done
  [ -n "$version" ] || usage
  valid_version "$version" || die "$version is not MAJOR.MINOR.PATCH"
  tag="v$version"
  state="$(release_state "$tag")"
  if [ "$state" = absent ]; then
    echo "release.sh: the release $tag is gone" >&2
    echo gone
    return
  fi
  if [ "$state" != draft ]; then
    echo "release.sh: $tag is published" >&2
    echo published
    return
  fi
  dir="$(mktemp -d "${TMPDIR:-/tmp}/release-signatures.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf '$dir'" RETURN
  gh release download "$tag" --repo "$(repo)" --dir "$dir" --pattern manifest.json \
    --pattern 'manifest.*.sig.json' >&2 ||
    die "could not download $tag's manifest and signatures"
  [ -f "$dir/manifest.json" ] || die "$tag's draft holds no manifest.json"
  tool="$(update_tool "$tag" "$dir")"
  local sigs=()
  for f in "$dir"/manifest.*.sig.json; do
    [ -e "$f" ] && sigs+=("$f")
  done
  if [ "${#sigs[@]}" -eq 0 ]; then
    echo "release.sh: nobody has signed $tag" >&2
    echo waiting
    return
  fi
  signer_set_args "$dir"
  code=0
  out="$("$tool" verify "$dir/manifest.json" "${sigs[@]}" ${channel_args[@]+"${channel_args[@]}"} \
    --expect-version "$version" 2>&1)" || code=$?
  printf '%s\n' "$out" >&2
  if [ "$code" = 0 ]; then
    echo complete
  elif grep -q '^missing ' <<<"$out"; then
    echo waiting
  else
    die "digestif-update verify could not check $tag's signatures"
  fi
}

# The channel (docs/releases.md, The channel): release/ on main, which every node reads from the
# first main-reading version, and the root of the `channel` branch, which an older node reads until
# it updates. Here only publish writes it; a recall, a revocation and a signer-set change are a
# signer's own, written to both addresses by `digestif-update`. The branch holds no workflow, so a
# push to it starts nothing.
channel_branch=channel
channel_dir=release
# How many of the newest published versions the release list keeps (docs/releases.md, The channel).
list_keep=7
scratch=()
cleanup() {
  local d
  for d in "${scratch[@]+"${scratch[@]}"}"; do
    git -C "$root" worktree remove --force "$d" >/dev/null 2>&1 || rm -rf "$d"
  done
}
trap cleanup EXIT

# Sets $scratch_path to a new directory removed on exit. Not a $(...): that would record it in a
# subshell's copy of $scratch.
scratch_dir() {
  scratch_path="$(mktemp -d "${TMPDIR:-/tmp}/digestif-release.XXXXXX")"
  scratch+=("$scratch_path")
}

version_option() {
  local version=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --version) [ $# -ge 2 ] || usage; version="${2#v}"; shift 2 ;;
      *) usage ;;
    esac
  done
  [ -n "$version" ] || usage
  valid_version "$version" || die "$version is not MAJOR.MINOR.PATCH"
  echo "$version"
}

# draft, prerelease, published, or absent (ci/release-state.sh); a read that fails is no answer, and
# fails the caller, which takes it with `state="$(release_state ...)"` so set -e stops there.
release_state() {
  bash "$root/ci/release-state.sh" "$1" --repo "$(repo)" || die "could not read the release $1"
}

# The identity the channel branch's commits carry: the release's own, never the git config of the
# machine running it. A runner with no identity configured has git refuse the commit ("unable to
# auto-detect email address"), and a person's identity would credit them with bookkeeping they did not
# write. The .invalid domain is one nobody can register, so no account is ever credited. An identity
# the caller puts in the environment (GIT_AUTHOR_*, GIT_COMMITTER_*) still wins over this. ISS-102360
release_identity=(-c "user.name=Digestif release" -c "user.email=release@digestif.invalid")

# The commit origin's channel branch is at, made with an empty index.json when it does not exist.
channel_head() {
  if git -C "$root" fetch --quiet --force origin \
    "refs/heads/$channel_branch:refs/remotes/origin/$channel_branch" 2>/dev/null; then
    git -C "$root" rev-parse "refs/remotes/origin/$channel_branch"
    return
  fi
  local index readme tree commit
  index="$(printf '%s\n' '{' '  "format": "digestif-feed-v0",' '  "releases": [],' \
    '  "revocations": []' '}' | git -C "$root" hash-object -w --stdin)"
  readme="$(printf '%s\n' '# The Digestif release channel' '' \
    'What every node reads to decide what to install: `index.json` and the signed documents it' \
    'names, for nodes older than the first that reads release/ on main; see' \
    '`docs/releases.md` on main, The channel.' | git -C "$root" hash-object -w --stdin)"
  tree="$(printf '100644 blob %s\tREADME.md\n100644 blob %s\tindex.json\n' "$readme" "$index" |
    git -C "$root" mktree)"
  commit="$(git "${release_identity[@]}" -C "$root" commit-tree "$tree" -m "The release channel")"
  if git -C "$root" push --quiet origin "$commit:refs/heads/$channel_branch" 2>/dev/null; then
    echo "release.sh: made the $channel_branch branch" >&2
    echo "$commit"
  else
    # Made by somebody else meanwhile: theirs.
    git -C "$root" fetch --quiet --force origin \
      "refs/heads/$channel_branch:refs/remotes/origin/$channel_branch" ||
      die "could not make or read the $channel_branch branch"
    git -C "$root" rev-parse "refs/remotes/origin/$channel_branch"
  fi
}

# Runs `$@ <worktree>` on a worktree of the channel's head and pushes what it changed as one
# commit titled $message; a push that lost a race starts again from the new head.
channel_commit() {
  local message="$1" attempt wt head
  shift
  for attempt in 1 2 3; do
    head="$(channel_head)"
    scratch_dir
    wt="$scratch_path"
    git -C "$root" worktree add --quiet --detach "$wt" "$head"
    "$@" "$wt"
    git -C "$wt" add --all
    if git -C "$wt" diff --cached --quiet; then
      echo "release.sh: the $channel_branch branch already holds it" >&2
      return
    fi
    git "${release_identity[@]}" -C "$wt" commit --quiet -m "$message"
    if git -C "$wt" push --quiet origin "HEAD:refs/heads/$channel_branch"; then
      echo "release.sh: $message on $channel_branch at $(git -C "$wt" rev-parse HEAD)" >&2
      return
    fi
    echo "release.sh: $channel_branch moved during attempt $attempt; trying again" >&2
  done
  die "could not push to $channel_branch"
}

# The ref on origin that says what became of the version $1: made once, by the push that lists it on
# main (it names that commit) or by `drop` before it deletes the release (it names dropped_claim's
# blob). Each makes it only while it does not exist, so a publish and a drop that overlap cannot both
# go through. It is neither a branch nor a tag, so it starts no workflow. ISS-530423
claim_ref() {
  echo "refs/release-claims/v$1"
}

# The object a dropped version's claim names, the same one for every version.
dropped_claim() {
  echo dropped | git -C "$root" hash-object -w --stdin
}

# The object the claim of the version $1 names on origin now, or nothing when it has none.
claim_read() {
  local line
  line="$(git -C "$root" ls-remote origin "$(claim_ref "$1")")" ||
    unread "could not read the claim of $1"
  echo "${line%%[[:space:]]*}"
}

# Pushes the commit checked out at $2 to main, making the claim of the version $1 in the same atomic
# push unless an earlier publish of it did. Stops the run when the version was dropped.
push_listing() {
  local version="$1" wt="$2" ref claim dropped
  ref="$(claim_ref "$version")"
  claim="$(claim_read "$version")" || exit $?
  dropped="$(dropped_claim)" || die "could not write the dropped claim"
  case "$claim" in
    "") git -C "$wt" push --quiet --atomic --force-with-lease="$ref:" origin \
      "HEAD:refs/heads/main" "HEAD:$ref" ;;
    "$dropped") die "v$version was dropped, so it is not listed; cut the next version" ;;
    *) git -C "$wt" push --quiet origin "HEAD:refs/heads/main" ;;
  esac
}

# Runs `$@ <worktree>` on a worktree of origin/main and pushes what it changed under release/ as one
# commit on main titled $message, claiming the version $2 (push_listing); a push that lost a race
# starts again from main's new head, as Land pushes main. A commit touching only release/ is no new code: ci/release-paths and
# ci/relay-release-paths name none of it, so its rollout tags nothing.
main_commit() {
  local message="$1" version="$2" attempt wt head
  shift 2
  for attempt in 1 2 3; do
    git -C "$root" fetch --quiet --force origin main:refs/remotes/origin/main ||
      die "could not fetch main"
    head="$(git -C "$root" rev-parse refs/remotes/origin/main)"
    scratch_dir
    wt="$scratch_path"
    git -C "$root" worktree add --quiet --detach "$wt" "$head"
    "$@" "$wt"
    git -C "$wt" add --all -- "$channel_dir"
    if git -C "$wt" diff --cached --quiet; then
      echo "release.sh: main's $channel_dir/ already holds it" >&2
      return
    fi
    git "${release_identity[@]}" -C "$wt" commit --quiet -m "$message"
    if push_listing "$version" "$wt"; then
      echo "release.sh: $message on main at $(git -C "$wt" rev-parse HEAD)" >&2
      return
    fi
    echo "release.sh: main or the claim of $version moved during attempt $attempt; trying again" >&2
  done
  die "could not push to main"
}

# The platform name ci/platforms.json gives this machine.
this_platform() {
  local os arch
  case "$(uname -s)" in
    Darwin) os=darwin ;;
    Linux) os=linux ;;
    *) die "no release platform for $(uname -s)" ;;
  esac
  case "$(uname -m)" in
    arm64 | aarch64) arch=arm64 ;;
    x86_64 | amd64) arch=x86_64 ;;
    *) die "no release platform for $(uname -m)" ;;
  esac
  echo "$os-$arch"
}

# The digestif-update that checks a version's signatures, downloaded into $2: the one the newest
# listed version no recall takes out holds for this machine, which both signers signed and members
# already run. The draft's own copy, which nobody has signed yet, only before any version is
# listed, so the version under review never vouches for itself; once a version is listed and every
# listed one is recalled there is no trusted copy to read, and this refuses rather than run the
# draft's. DIGESTIF_UPDATE names another.
update_tool() {
  local tag="$1" dir="$2" platform from
  if [ -n "${DIGESTIF_UPDATE:-}" ]; then
    echo "$DIGESTIF_UPDATE"
    return
  fi
  platform="$(this_platform)"
  from="$(published_tag "$tag" "$dir")" || exit $?
  if [ "$from" = recalled ]; then
    die "every version the release list names is recalled, so no signed digestif-update can check $tag and its own is never run; set DIGESTIF_UPDATE to one"
  elif [ -z "$from" ] && [[ "$tag" == relay-v* ]]; then
    die "no node version is published yet, so no digestif-update can check $tag; set DIGESTIF_UPDATE to one"
  elif [ -z "$from" ]; then
    echo "release.sh: no version is published yet, so $tag's own digestif-update checks it" >&2
    from="$tag"
  else
    echo "release.sh: checking with the digestif-update of $from, the newest listed version" >&2
  fi
  mkdir -p "$dir/tool"
  gh release download "$from" --repo "$(repo)" --dir "$dir/tool" --clobber \
    --pattern "digestif-update-$platform" >/dev/null ||
    die "the release $from holds no digestif-update-$platform; set DIGESTIF_UPDATE to one"
  chmod 755 "$dir/tool/digestif-update-$platform"
  echo "$dir/tool/digestif-update-$platform"
}

# The tag of the newest version other than $1 the release list names that no recall takes out;
# nothing before the first, and `recalled` when the list names another version and a recall takes
# out every one, which is no first version: the list on main, with the take-backs channel_read
# reads, and the branch's list and recalls while main's names no version. No GitHub mark decides it, so a recalled
# version's digestif-update never vouches for the next one. A relay tag (relay-v...) names no listed
# version, and a relay release holds no digestif-update.
published_tag() {
  local exclude="${1#v}" dir="$2/published" v list
  channel_read "$dir/channel"
  list="$dir/channel/index.json"
  if ! jq -e '.releases | length > 0' "$list" >/dev/null; then
    local head
    head="$(branch_read)"
    if [ -n "$head" ]; then
      git -C "$root" show "$head:index.json" >"$dir/branch-index.json" ||
        unread "could not read the $channel_branch branch's index.json"
      list="$dir/branch-index.json"
    fi
  fi
  v="$(newest_unrecalled "$list" "$exclude")"
  if [ -n "$v" ]; then
    echo "v$v"
  elif jq -e --arg not "$exclude" 'any(.releases[]; .version != $not)' "$list" >/dev/null; then
    echo recalled
  fi
}

# The newest version the index at $1 lists, other than $2, that none of its recalls names.
newest_unrecalled() {
  jq -r --arg not "$2" '
    def key: split(".") | map(tonumber);
    [ (.recalls // [])[].version ] as $recalled
    | [ .releases[].version | select(. != $not and (. as $v | $recalled | any(. == $v) | not)) ]
    | sort_by(key) | last // empty' "$1"
}

# Downloads the release's manifest and every signer's signature asset (manifest.<signer>.sig.json)
# into $3 and verifies them as a node does, writing the signatures every signer gave as
# $3/manifest.sig.json. Exits 75 while a signer has not signed.
verified_signatures() {
  local tag="$1" version="$2" dir="$3" tool sigs=() f
  gh release download "$tag" --repo "$(repo)" --dir "$dir/assets" --clobber \
    --pattern manifest.json --pattern 'manifest.*.sig.json' >/dev/null ||
    die "could not download the manifest of $tag"
  [ -f "$dir/assets/manifest.json" ] || die "the release $tag holds no manifest.json"
  for f in "$dir"/assets/manifest.*.sig.json; do
    [ -e "$f" ] && sigs+=("$f")
  done
  tool="$(update_tool "$tag" "$dir")"
  signer_set_args "$dir"
  if ! "$tool" verify "$dir/assets/manifest.json" "${sigs[@]+"${sigs[@]}"}" \
    ${channel_args[@]+"${channel_args[@]}"} \
    --expect-version "$version" --out "$dir/manifest.sig.json" >"$dir/verify.out"; then
    cat "$dir/verify.out" >&2
    if grep -q '^missing ' "$dir/verify.out"; then
      echo "release.sh: $tag waits for signatures; nothing was published" >&2
      exit 75
    fi
    die "the signatures of $tag do not verify"
  fi
  cat "$dir/verify.out" >&2
}

# Uploads $2/manifest.sig.json, the signatures verified_signatures kept, to the release $1 as its
# manifest.sig.json: the one signatures file a node reads, which the release list names.
upload_signatures() {
  gh release upload "$1" "$2/manifest.sig.json" --repo "$(repo)" --clobber >/dev/null ||
    die "could not upload manifest.sig.json to $1"
  echo "release.sh: uploaded manifest.sig.json to $1" >&2
}

cmd_candidate() {
  local version tag state dir
  version="$(version_option "$@")"
  tag="v$version"
  fetch
  git -C "$root" rev-parse --verify --quiet "refs/tags/$tag" >/dev/null || die "there is no tag $tag"
  state="$(release_state "$tag")"
  case "$state" in
    absent) die "the release $tag is gone, so there is nothing to send to the test nodes" ;;
    published)
      echo "release.sh: $tag is already published" >&2
      echo "$tag"
      return
      ;;
  esac
  scratch_dir
  dir="$scratch_path"
  verified_signatures "$tag" "$version" "$dir"
  upload_signatures "$tag" "$dir"
  if [ "$state" = draft ]; then
    # Its archives must be fetchable by a test node, and the front page must not offer it yet.
    gh release edit "$tag" --repo "$(repo)" --draft=false --prerelease --latest=false >/dev/null
    echo "release.sh: published $tag as a prerelease" >&2
  fi
  gh workflow run release.yml --repo "$(repo)" --ref main -f candidate="$version" >/dev/null ||
    die "could not dispatch the Release workflow for the candidate $version"
  echo "release.sh: dispatched the Release workflow on main with candidate $version" >&2
  echo "$tag"
}

# The word for the newest test-node run of the version, from the run as test_nodes_read gives it on
# stdin, for $1, the platforms as a JSON array of names. A platform's nodes are its
# `test node <platform>` job and, where it has one, its `spare test node <platform>`: one of them
# succeeding is the platform's yes, and a node no runner has taken is not waited for once the other
# said yes. The version `failed` only through the step the workflow runs on a node's no, whichever
# node it is. A node that has started is always heard out: one that ended with neither a yes nor a no
# (its limit, a trial with no verdict, a download) keeps the run from passing whatever the other
# said, since a version that hangs on one image ends that way. A job no runner took has runner_id 0 (null
# while it waits) and no steps; no steps alone does not say so, since a runner can take a job and end
# before its first step is recorded.
test_nodes_verdict() {
  jq -r --argjson platforms "$1" '
    [ .jobs[] | select(.name | test("^(spare )?test node ")) ] as $nodes
    | if any($nodes[]; any(.steps[]?; .name == "the version failed on this node" and .conclusion == "failure"))
      then "failed"
      elif any($nodes[]; .status == "in_progress") then "running"
      elif all($nodes[]; .conclusion == "success" or ((.runner_id // 0) == 0 and (.steps // []) == []))
        and all($platforms[]; . as $p
          | any($nodes[]; (.name | sub("^(spare )?test node "; "")) == $p and .conclusion == "success"))
      then "passed"
      elif .status != "completed" then "running"
      else "silent" end'
}

# Run $1 as {status, jobs}, the jobs being its latest attempt's as GitHub's API gives them: `gh run
# view` leaves out runner_id. The status is read first, so a completed run's jobs have all ended.
test_nodes_read() {
  local status jobs
  status="$(gh run view "$1" --repo "$(repo)" --json status --jq .status)" || return 1
  jobs="$(gh api --paginate "repos/$(repo)/actions/runs/$1/jobs?per_page=100" --jq '.jobs[]')" || return 1
  jq -s --arg status "$status" '{ status: $status, jobs: . }' <<<"$jobs"
}

# The id of the newest test-node run of version $1, or nothing.
test_nodes_run() {
  gh run list --repo "$(repo)" --workflow release.yml --event workflow_dispatch --limit 50 \
    --json databaseId,displayTitle \
    --jq "[ .[] | select(.displayTitle == \"Test nodes $1\") ] | first | .databaseId // empty"
}

# Cancels the test-node run of version $1 when it has not completed: no rollout reads the nodes of a
# published version, and one no runner took would fail the run and be retried (ci/release-retry.sh).
# Never fails its caller, since the version is out either way.
cancel_test_nodes() {
  local run status
  run="$(test_nodes_run "$1")" || run=""
  [ -n "$run" ] || return 0
  status="$(gh run view "$run" --repo "$(repo)" --json status --jq .status)" || status=""
  case "$status" in
    "" | completed) return 0 ;;
  esac
  gh run cancel "$run" --repo "$(repo)" >/dev/null ||
    echo "release.sh: could not cancel the test-node run $run, which nothing waits for" >&2
}

cmd_test_nodes() {
  local version run read platforms word
  version="$(version_option "$@")"
  fetch
  platforms="$(git -C "$root" show refs/remotes/origin/main:ci/platforms.json |
    jq -c '[.platforms[].platform]')"
  run="$(test_nodes_run "$version")" || die "could not list the Release runs"
  if [ -z "$run" ]; then
    word=silent
  else
    read="$(test_nodes_read "$run")" || die "could not read the test-node run $run"
    word="$(test_nodes_verdict "$platforms" <<<"$read")"
  fi
  echo "$word"
  case "$word" in
    passed) ;;
    failed) exit 1 ;;
    *) exit 75 ;;
  esac
}

# The https url of a release asset.
asset_url() {
  echo "https://github.com/$(repo)/releases/download/$1/$2"
}

# Lists $1 in $2/index.json, in version order, named by its release's manifest.json and
# manifest.sig.json, then trims the list to the $list_keep newest plus the newest no recall takes out
# when it is older; a recall goes with its version's entry. Every take-back the branch holds that
# main lacks is copied in first, so the list never names a version before the set that signed it.
publish_main() {
  local version="$1" wt="$2" dir tag
  dir="$wt/$channel_dir"
  tag="v$version"
  [ -f "$dir/index.json" ] || die "main has no $channel_dir/index.json"
  fold_branch_takebacks "$dir"
  jq --arg v "$version" --arg m "$(asset_url "$tag" manifest.json)" \
    --arg s "$(asset_url "$tag" manifest.sig.json)" --argjson keep "$list_keep" '
    def key: split(".") | map(tonumber);
    ([ (.recalls // [])[].version ]) as $recalled
    | (.releases | map(select(.version != $v)) + [ { version: $v, manifest: $m, signatures: $s } ]
       | sort_by(.version | key)) as $all
    | ($all | .[(if length > $keep then length - $keep else 0 end):]) as $newest
    | ([ $all[] | select(.version as $x | $recalled | any(. == $x) | not) ] | last) as $unrecalled
    | .releases = (if $unrecalled == null or any($newest[]; .version == $unrecalled.version)
        then $newest else [ $unrecalled ] + $newest end)
    | ([ .releases[].version ]) as $listed
    | if has("recalls")
      then .recalls = [ .recalls[] | select(.version as $x | $listed | any(. == $x)) ]
      else . end' "$dir/index.json" >"$dir/index.json.next"
  mv "$dir/index.json.next" "$dir/index.json"
  # The files of a recall whose version left the list.
  local f r
  for f in "$dir"/recalls/*.json; do
    [ -e "$f" ] || continue
    r="${f#"$dir/"}"
    r="${r%.sig.json}"
    r="${r%.json}"
    jq -e --arg d "$r.json" 'any((.recalls // [])[]; .document == $d)' "$dir/index.json" >/dev/null ||
      rm -f "$f"
  done
}

# Lists $1 on the branch checked out at $2, its manifest and signatures copied from $3, as the
# branch has always listed a version.
publish_branch() {
  local version="$1" from="$2" wt="$3"
  rm -rf "$wt/candidate"
  if jq -e --arg v "$version" 'any(.releases[]; .version == $v)' "$wt/index.json" >/dev/null; then
    return
  fi
  [ ! -e "$wt/$version" ] || die "$channel_branch already has $version/"
  mkdir -p "$wt/$version"
  cp "$from/manifest.json" "$from/manifest.sig.json" "$wt/$version/"
  jq --arg v "$version" '.releases = (.releases
      + [ { version: $v, manifest: "\($v)/manifest.json", signatures: "\($v)/manifest.sig.json" } ]
      | sort_by(.version | split(".") | map(tonumber)))' "$wt/index.json" >"$wt/index.json.next"
  mv "$wt/index.json.next" "$wt/index.json"
}

# Whether a publish of $1 also lists it on the branch (docs/releases.md, The channel branch, for
# nodes older than the move): only when no version the branch names that reads main (its tag holds
# release/index.json) is unrecalled on the branch and installable there under the channel's trust
# now, so a node still reading the branch always finds a version that takes it to main. A node
# adopts a signer-set change before it judges a release, so a hop its old signers signed alone
# takes it nowhere once the set moves. Otherwise a publish writes main alone. $2 is a scratch
# directory.
branch_wants() {
  local version="$1" dir="$2/branch-hop" head v manifest sigs tool=""
  head="$(branch_read)"
  [ -n "$head" ] || return 1
  mkdir -p "$dir"
  while IFS=$'\t' read -r v manifest sigs; do
    git -C "$root" cat-file -e "refs/tags/v$v:$channel_dir/index.json" 2>/dev/null || continue
    case "$manifest$sigs" in
      /* | *..* | http*) continue ;;
    esac
    if [ -z "$tool" ]; then
      tool="$(update_tool "v$version" "$dir")" || exit $?
      signer_set_args "$dir"
    fi
    rm -rf "$dir/hop"
    mkdir -p "$dir/hop"
    git -C "$root" show "$head:$manifest" >"$dir/hop/manifest.json" &&
      git -C "$root" show "$head:$sigs" >"$dir/hop/manifest.sig.json" ||
      unread "could not read $v's manifest and signatures on the $channel_branch branch"
    if "$tool" verify "$dir/hop/manifest.json" "$dir/hop/manifest.sig.json" \
      ${channel_args[@]+"${channel_args[@]}"} --expect-version "$v" >"$dir/hop/verify.out" 2>&1; then
      echo "release.sh: the $channel_branch branch names $v, which reads main and verifies" >&2
      return 1
    fi
    echo "release.sh: the $channel_branch branch names $v, which reads main but does not verify under the channel's trust now:" >&2
    cat "$dir/hop/verify.out" >&2
  done < <(git -C "$root" show "$head:index.json" | jq -r '
    [ (.recalls // [])[].version ] as $recalled
    | .releases[] | select(.version as $v | $recalled | any(. == $v) | not)
    | [ .version, .manifest, .signatures ] | @tsv')
  echo "release.sh: no unrecalled version the $channel_branch branch names reads main and verifies, so it lists this one" >&2
  return 0
}

# Whether the deployed relay answers https://digestif.io/install.sh from the release GitHub marks
# Latest: a relay whose tag does not hold relay/src/install-render.ts proxies
# releases/latest/download/install.sh, and one that holds it renders the script from the release
# list. A relay whose version or tag cannot be read is taken to read the mark, since marking a
# version that is published is harmless and a script left at an older version is not. DIG-471
relay_reads_latest() {
  local version
  version="$(curl -fsSL --retry 2 --max-time 20 "$relay_version_url" | jq -r '.relay_version // empty')" ||
    version=""
  if ! valid_version "$version" ||
    ! git -C "$root" cat-file -e "refs/tags/relay-v$version:relay/src/install-render.ts" 2>/dev/null; then
    echo "release.sh: the deployed relay (${version:-unread}) answers install.sh from Latest" >&2
    return 0
  fi
  return 1
}

cmd_publish() {
  local version tag state dir have latest
  version="$(version_option "$@")"
  tag="v$version"
  fetch
  state="$(release_state "$tag")"
  [ "$state" != absent ] || die "the release $tag is gone"
  scratch_dir
  dir="$scratch_path"
  # The combined signatures the list names: candidate uploads them; a version sent to the test
  # nodes before candidate did gets them now.
  have="$(gh release view "$tag" --repo "$(repo)" --json assets --jq '.assets[].name')" ||
    die "could not read the release $tag"
  if ! grep -qxF manifest.sig.json <<<"$have"; then
    verified_signatures "$tag" "$version" "$dir"
    upload_signatures "$tag" "$dir"
  fi
  gh release download "$tag" --repo "$(repo)" --dir "$dir/listed" --clobber \
    --pattern manifest.json --pattern manifest.sig.json >/dev/null ||
    die "could not download the manifest and signatures of $tag"
  local both=false
  if branch_wants "$version" "$dir"; then both=true; fi
  main_commit "Publish $version" "$version" publish_main "$version"
  [ "$both" = false ] || channel_commit "Publish $version" publish_branch "$version" "$dir/listed"
  latest=false
  if relay_reads_latest; then latest=true; fi
  gh release edit "$tag" --repo "$(repo)" --draft=false --prerelease=false --latest="$latest" >/dev/null
  echo "release.sh: $tag is published, and listed in release/index.json on main" >&2
  cancel_test_nodes "$version"
  echo "$tag"
}

# Prints where the version $1 is listed, main's release/index.json or the channel branch's
# index.json, and nothing when neither lists it. Exits 75 when either list could not be read. Called
# in a $(...), which set -e does not reach into, so each read says its own failure.
listed_on() {
  local version="$1" head at answer
  git -C "$root" fetch --quiet --force origin main:refs/remotes/origin/main ||
    unread "could not fetch main"
  head="$(branch_read)" || exit $?
  for at in "refs/remotes/origin/main:$channel_dir/index.json" ${head:+"$head:index.json"}; do
    answer="$(git -C "$root" show "$at" |
      jq -r --arg v "$version" 'any(.releases[]; .version == $v)')" || answer=""
    case "$answer" in
      true)
        case "$at" in
          refs/*) echo "main's $channel_dir/index.json" ;;
          *) echo "the $channel_branch branch's index.json" ;;
        esac
        return
        ;;
      false) ;;
      *) unread "could not read the release list at $at" ;;
    esac
  done
}

# Makes the claim of the version $1 a drop's, before its release is deleted. Answers no when a publish
# has it, which lists the version whatever a list read before said.
claim_drop() {
  local ref dropped claim
  ref="$(claim_ref "$1")"
  dropped="$(dropped_claim)" || die "could not write the dropped claim"
  git -C "$root" push --quiet --force-with-lease="$ref:" origin "$dropped:$ref" && return 0
  # Refused, or made by a push that answered an error: what origin holds says which.
  claim="$(claim_read "$1")" || exit $?
  [ -n "$claim" ] || unread "could not claim $1 to drop it"
  [ "$claim" = "$dropped" ]
}

cmd_drop() {
  local version tag state listed
  version="$(version_option "$@")"
  tag="v$version"
  fetch
  state="$(release_state "$tag")"
  case "$state" in
    published)
      echo "release.sh: $tag is published, which only a recall undoes; nothing is dropped" >&2
      return
      ;;
    absent) echo "release.sh: there is no release $tag" >&2 ;;
    *)
      listed="$(listed_on "$version")"
      if [ -n "$listed" ]; then
        echo "release.sh: $tag is a $state release that $listed lists, which only a recall undoes; nothing is dropped" >&2
        return
      fi
      if ! claim_drop "$version"; then
        echo "release.sh: a publish of $tag has listed it, which only a recall undoes; nothing is dropped" >&2
        return
      fi
      gh release delete "$tag" --repo "$(repo)" --yes >/dev/null || die "could not delete the release $tag"
      echo "release.sh: deleted the $state release $tag; the tag stays" >&2
      ;;
  esac
}

# ---- the relay line ----

# The newest relay tag, and the newest relay tag on a commit.
newest_relay_tag() { newest_tag relay-v 'relay-v[0-9]*'; }
newest_relay_tag_at() { newest_tag relay-v --points-at "$1" 'relay-v[0-9]*'; }

relay_next_patch() {
  local newest
  newest="$(newest_relay_tag)"
  next_version "${newest#relay-v}"
}

# ci/relay-release-paths at a commit, one pathspec per line.
relay_paths_at() {
  git -C "$root" show "$1:ci/relay-release-paths" | grep -v -e '^#' -e '^[[:space:]]*$'
}

# relay/wrangler.jsonc at a commit with its "env" object and its comment lines removed: the part a
# bundle carries. The object is the one opened by `  "env": {` at the file's two-space indentation
# and closed by the next `  }` at that indentation. A file naming "env" some other way prints the
# whole file, so a layout this cannot read counts as moved, never as unmoved.
wrangler_top_level() {
  local text
  text="$(git -C "$root" show "$1:relay/wrangler.jsonc" 2>/dev/null)" || return 0
  if grep -q '^  "env": {$' <<<"$text"; then
    printf '%s\n' "$text" | awk '
      /^  "env": \{$/ { skip = 1; next }
      skip && /^  \},?$/ { skip = 0; next }
      skip { next }
      /^[[:space:]]*\/\// { next }
      { print }'
  else
    printf '%s\n' "$text"
  fi
}

# The relay release paths that moved between $1 and $2, one per line; relay/wrangler.jsonc only
# when its top level moved.
relay_moved() {
  local from="$1" to="$2" specs=() line
  while IFS= read -r line; do specs+=("$line"); done < <(relay_paths_at "$to")
  [ "${#specs[@]}" -gt 0 ] || die "ci/relay-release-paths at $to names no path"
  git -C "$root" diff --name-only "$from" "$to" -- "${specs[@]}" | while IFS= read -r line; do
    if [ "$line" = relay/wrangler.jsonc ] &&
      [ "$(wrangler_top_level "$from")" = "$(wrangler_top_level "$to")" ]; then
      echo "release.sh: relay/wrangler.jsonc moved only in its environments" >&2
      continue
    fi
    echo "$line"
  done
}

# Whether the relay line moved between its newest tag and $1: `changed` or `unchanged`.
relay_word() {
  local target="$1" newest moved
  newest="$(newest_relay_tag)"
  if [ -z "$newest" ]; then
    echo "release.sh: no relay tag yet" >&2
    echo changed
    return
  fi
  if ! git -C "$root" cat-file -e "$target:ci/relay-release-paths" 2>/dev/null; then
    echo "release.sh: $target has no ci/relay-release-paths" >&2
    echo changed
    return
  fi
  moved="$(relay_moved "$newest" "$target")"
  if [ -n "$moved" ]; then
    echo "release.sh: since $newest: $(printf '%s' "$moved" | tr '\n' ' ')" >&2
    echo changed
  else
    echo "release.sh: nothing a relay serves moved since $newest" >&2
    echo unchanged
  fi
}

sha_option() {
  local sha=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --sha) [ $# -ge 2 ] || usage; sha="$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  echo "$sha"
}

cmd_relay_changed() {
  local sha target
  sha="$(sha_option "$@")"
  fetch
  target="$(target_commit "$sha")"
  relay_word "$target"
}

# ---- the order between relay releases (docs/releases.md) ----

# The entries $2 of ci/relay-release-order at the commit $1, one value per line; nothing for a commit
# that has no such file. A line that is no entry stops the run.
order_entries() {
  local text kind value rest
  text="$(git -C "$root" show "$1:ci/relay-release-order" 2>/dev/null)" || return 0
  while read -r kind value rest; do
    case "$kind" in
      "" | "#"*) continue ;;
      relay) [[ "$value" =~ ^(https|file)://. ]] || die "ci/relay-release-order: relay $value is no url" ;;
      served) valid_version "$value" || die "ci/relay-release-order: served $value is not MAJOR.MINOR.PATCH" ;;
      needs) [[ "$value" =~ ^[0-9a-f]{40}$ ]] || die "ci/relay-release-order: needs $value is no full commit id" ;;
      *) die "ci/relay-release-order: $kind is no entry" ;;
    esac
    if [ "$kind" = "$2" ]; then echo "${value%/}"; fi
  done <<<"$text"
}

# The tags of the Durable Object migration steps relay/wrangler.jsonc lists at a commit, one per line.
relay_steps() {
  local top tags
  top="$(wrangler_top_level "$1")"
  tags="$(grep -oE '"tag"[[:space:]]*:[[:space:]]*"[^"]+"' <<<"$top" | sed -E 's/.*"([^"]+)"$/\1/' || true)"
  if [ -z "$tags" ] && grep -qE '"migrations"[[:space:]]*:' <<<"$top"; then
    die "relay/wrangler.jsonc at $1 lists migrations and no tag this reads"
  fi
  printf '%s\n' "$tags"
}

# Whether the version $1 is older than $2.
version_older() {
  local a b i
  IFS=. read -r -a a <<<"$1"
  IFS=. read -r -a b <<<"$2"
  for i in 0 1 2; do
    [ "${a[$i]}" -eq "${b[$i]}" ] || { [ "${a[$i]}" -lt "${b[$i]}" ] && return 0 || return 1; }
  done
  return 1
}

relay_tag_of() {
  git -C "$root" rev-parse --verify --quiet "refs/tags/relay-v$1^{commit}" >/dev/null ||
    die "there is no tag relay-v$1, which $2"
  echo "relay-v$1"
}

# The tag of the oldest relay release any relay named at the commit $1 serves; each relay is asked
# once. Exits 3 when one does not answer: 75 is main moved, to the job that runs `relay tag`.
served_by_every_relay() {
  local url version oldest="" relays
  relays="$(order_entries "$1" relay)" || exit 1
  [ -n "$relays" ] || die "ci/relay-release-order at $1 names no relay"
  while IFS= read -r url; do
    version="$(curl -fsSL --retry 2 --max-time 20 "$url/v0/version" | jq -r '.relay_version // empty')" &&
      valid_version "$version" || {
      echo "release.sh: held: could not read the relay release $url serves" >&2
      exit 3
    }
    echo "release.sh: $url serves relay $version" >&2
    if [ -z "$oldest" ] || version_older "$version" "$oldest"; then oldest="$version"; fi
  done <<<"$relays"
  relay_tag_of "$oldest" "a relay serves"
}

# The commits after $1 up to $2 that moved a relay release path, newest first.
relay_commits() {
  local commits c moved
  commits="$(git -C "$root" rev-list --first-parent "$1..$2")"
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    moved="$(relay_moved "$c^" "$c" 2>/dev/null)" || die "could not read what $c moved"
    if [ -n "$moved" ]; then echo "$c"; fi
  done <<<"$commits"
}

# Why a relay release of the commit $2 does not keep the order, when every relay serves what the
# tag $1 holds, one reason per line; nothing when it keeps it.
order_reasons() {
  local base="$1" commit="$2" need needs old now steps commits moved elsewhere
  needs="$(order_entries "$commit" needs)" || exit 1
  while IFS= read -r need; do
    [ -n "$need" ] || continue
    git -C "$root" merge-base --is-ancestor "$need" "$commit" 2>/dev/null ||
      die "ci/relay-release-order at $commit needs $need, which is no commit before it"
    git -C "$root" merge-base --is-ancestor "$need" "$base" ||
      echo "it needs $need live on every relay first, and $base does not hold it"
  done <<<"$needs"
  old="$(relay_steps "$base")" && now="$(relay_steps "$commit")" || exit 1
  steps="$(comm -13 <(sort -u <<<"$old") <(sort -u <<<"$now") | tr '\n' ' ')"
  [ -n "$steps" ] || return 0
  commits="$(relay_commits "$base" "$commit")" || exit 1
  if [ "$(grep -c . <<<"$commits")" -ne 1 ]; then
    echo "Durable Object migration step ${steps% } is released alone, and since $base these commits changed what a relay serves: $(tr '\n' ' ' <<<"$commits")"
    return 0
  fi
  moved="$(relay_moved "$base" "$commit" 2>/dev/null)" || die "could not read what $commit moved"
  elsewhere="$(grep -vE '^(relay/(src|scripts)/|relay/[^/]+$|ci/|\.github/)' <<<"$moved" | tr '\n' ' ' || true)"
  [ -z "$elsewhere" ] ||
    echo "Durable Object migration step ${steps% } is released alone, and its commit also changes $elsewhere"
}

# Why a relay release of the commit $1 does not keep the order, one reason per line. The `served`
# line of $2's file answers first and asks no relay: every relay serves that release or a newer one,
# so an order kept against it is kept. Else the relays $2's file names are asked, once per run.
order_base=""
order_check() {
  local served floor
  order_why=""
  if [ -n "$order_base" ]; then
    order_why="$(order_reasons "$order_base" "$1")" || exit $?
    return
  fi
  served="$(order_entries "$2" served)" || exit $?
  if [ -z "$served" ]; then
    [ -z "$(order_entries "$2" needs)" ] || die "ci/relay-release-order at $2 has a needs line and no served line"
    return
  fi
  floor="$(relay_tag_of "$served" "ci/relay-release-order names")" || exit $?
  order_why="$(order_reasons "$floor" "$1")" || exit $?
  [ -n "$order_why" ] || return 0
  order_base="$(served_by_every_relay "$2")" || exit $?
  order_why="$(order_reasons "$order_base" "$1")" || exit $?
}

# Exits 3, saying why the order between relay releases holds the commit $1.
order_held() {
  echo "release.sh: a relay release of $1 is held by ci/relay-release-order's order:" >&2
  sed 's/^/release.sh:   /' <<<"$2" >&2
  exit 3
}

cmd_relay_order() {
  local at=HEAD commit
  while [ $# -gt 0 ]; do
    case "$1" in
      --at) [ $# -ge 2 ] || usage; at="$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  fetch
  commit="$(git -C "$root" rev-parse --verify --quiet "$at^{commit}")" || die "$at names no commit"
  order_check "$commit" "$commit"
  [ -z "$order_why" ] || order_held "$commit" "$order_why"
  echo "release.sh: a relay release of $commit keeps the order between relay releases" >&2
}

# Tags the commit $1 with the next relay patch, pushes the tag and says so; sets relay_tagged.
push_relay_tag() {
  relay_tagged="relay-v$(relay_next_patch)"
  git -C "$root" tag "$relay_tagged" "$1"
  push_tag "$relay_tagged" "$1" || {
    git -C "$root" tag -d "$relay_tagged" >/dev/null
    die "could not push $relay_tagged"
  }
  echo "release.sh: tagged $1 as $relay_tagged; the Relay release workflow builds its draft" >&2
}

# The order holds the commit $1 for the reasons $2: tags the newest commit before it, after the
# newest relay tag, that moved a relay release path and keeps the order, and exits 3.
tag_before() {
  local target="$1" why="$2" newest commits c
  newest="$(newest_relay_tag)"
  commits=""
  if [ -n "$newest" ]; then
    commits="$(relay_commits "$newest" "$target")" || exit $?
  fi
  while IFS= read -r c; do
    [ -n "$c" ] && [ "$c" != "$target" ] || continue
    order_check "$c" "$target"
    if [ -z "$order_why" ]; then
      push_relay_tag "$c"
      break
    fi
  done <<<"$commits"
  order_held "$target" "$why"
}

cmd_relay_tag() {
  local sha target existing
  sha="$(sha_option "$@")"
  fetch
  target="$(target_commit "$sha")"
  existing="$(newest_relay_tag_at "$target")"
  if [ -n "$existing" ]; then
    echo "release.sh: origin/main $target is already $existing" >&2
    echo "$existing"
    return
  fi
  if [ "$(relay_word "$target")" != changed ]; then
    echo unchanged
    return
  fi
  order_check "$target" "$target"
  [ -z "$order_why" ] || tag_before "$target" "$order_why"
  push_relay_tag "$target"
  echo "$relay_tagged"
}

cmd_relay() {
  [ $# -ge 1 ] || usage
  local sub="$1"
  shift
  case "$sub" in
    changed) cmd_relay_changed "$@" ;;
    tag) cmd_relay_tag "$@" ;;
    order) cmd_relay_order "$@" ;;
    *) usage ;;
  esac
}

# Exits 75: the channel could not be read, which says nothing about the version.
unread() {
  echo "release.sh: $*" >&2
  exit 75
}

# Exits 1: the channel does not offer the version as a node would take it.
not_offered() {
  echo "release.sh: $*" >&2
  echo absent
  exit 1
}

# The channel branch's commit as origin holds it now, never made; nothing when there is no branch.
branch_read() {
  local code=0
  git -C "$root" ls-remote --exit-code --heads origin "$channel_branch" >/dev/null 2>&1 || code=$?
  case "$code" in
    0) ;;
    2) return ;;
    *) unread "could not read the $channel_branch branch" ;;
  esac
  git -C "$root" fetch --quiet --force origin \
    "refs/heads/$channel_branch:refs/remotes/origin/$channel_branch" ||
    unread "could not fetch the $channel_branch branch"
  git -C "$root" rev-parse "refs/remotes/origin/$channel_branch"
}

# Copies into the channel directory $1 every take-back the branch holds that $1/index.json lacks: a
# revocation and a signer-set change always, a recall only while $1 lists its version, so a recall
# trimmed with its version is not brought back. A document both hold with the same bytes takes the
# signatures of both. An older digestif-update writes a take-back to the branch alone, so this is
# how main's readers meet it from the first check of a version (docs/releases.md, How installed
# nodes move). The files are signed and every reader checks them against its own set, so copying
# them vouches for nothing.
fold_branch_takebacks() {
  local dir="$1" head list entry doc sigs version
  head="$(branch_read)"
  [ -n "$head" ] || return 0
  git -C "$root" show "$head:index.json" >"$dir/.branch-index.json" ||
    unread "could not read the $channel_branch branch's index.json"
  for list in revocations signers recalls; do
    while IFS= read -r entry; do
      doc="$(jq -r .document <<<"$entry")"
      sigs="$(jq -r .signatures <<<"$entry")"
      case "$doc$sigs" in
        /* | *..* | http*) continue ;;
      esac
      if [ "$list" = recalls ]; then
        version="$(jq -r '.version // empty' <<<"$entry")"
        jq -e --arg v "$version" 'any(.releases[]; .version == $v)' "$dir/index.json" >/dev/null ||
          continue
      fi
      if jq -e --arg l "$list" --arg d "$doc" 'any((.[$l] // [])[]; .document == $d)' \
        "$dir/index.json" >/dev/null; then
        # Both hold it: the same bytes take every signature either holds.
        if [ -f "$dir/$doc" ] && git -C "$root" show "$head:$doc" | cmp -s - "$dir/$doc" &&
          [ -f "$dir/$sigs" ]; then
          git -C "$root" show "$head:$sigs" 2>/dev/null |
            jq -s '{ signatures: ([ .[].signatures[] ] | unique_by(.key)) }' - "$dir/$sigs" \
              >"$dir/$sigs.next" || unread "could not read $sigs on the $channel_branch branch"
          if [ "$(jq -c '[ .signatures[].key ] | sort' "$dir/$sigs.next")" = \
            "$(jq -c '[ .signatures[].key ] | sort' "$dir/$sigs")" ]; then
            rm -f "$dir/$sigs.next"
          else
            mv "$dir/$sigs.next" "$dir/$sigs"
            echo "release.sh: took the $channel_branch branch's signatures of $doc" >&2
          fi
        fi
        continue
      fi
      mkdir -p "$(dirname "$dir/$doc")" "$(dirname "$dir/$sigs")"
      git -C "$root" show "$head:$doc" >"$dir/$doc" &&
        git -C "$root" show "$head:$sigs" >"$dir/$sigs" ||
        unread "could not read $doc on the $channel_branch branch"
      jq --arg l "$list" --argjson e "$entry" '.[$l] = ((.[$l] // []) + [ $e ])' "$dir/index.json" \
        >"$dir/index.json.next"
      mv "$dir/index.json.next" "$dir/index.json"
      echo "release.sh: $doc is on the $channel_branch branch and not on main; read with main's" >&2
    done < <(jq -c --arg l "$list" '(.[$l] // [])[]' "$dir/.branch-index.json")
  done
  rm -f "$dir/.branch-index.json"
}

# The channel as every check here reads it, laid out in the directory $1: release/ of origin/main as
# fetched now (a feed with no releases where main holds none), with every take-back the branch holds
# that main lacks (fold_branch_takebacks).
channel_read() {
  local dir="$1"
  mkdir -p "$dir"
  git -C "$root" fetch --quiet --force origin main:refs/remotes/origin/main ||
    unread "could not fetch main"
  if git -C "$root" cat-file -e "refs/remotes/origin/main:$channel_dir/index.json" 2>/dev/null; then
    git -C "$root" archive "refs/remotes/origin/main" "$channel_dir" | tar -x -C "$dir" --strip-components 1 ||
      unread "could not export main's $channel_dir/"
  else
    printf '%s\n' '{ "format": "digestif-feed-v0", "releases": [], "revocations": [] }' >"$dir/index.json"
  fi
  fold_branch_takebacks "$dir"
}

# The trust every `digestif-update verify` here checks against (docs/releases.md, The channel): the
# one a node reading the channel holds, read with --channel from the channel channel_read lays out in
# $1/channel: the build's set advanced by the channel's signers/ chain, with its revocations applied.
# Sets channel_args.
channel_args=()
signer_set_args() {
  local dir="$1"
  channel_args=()
  channel_read "$dir/channel"
  channel_args=(--channel "$dir/channel/")
}

# Checks every artifact of the manifest in $1 against its size and sha256, fetched over https as a
# node fetches it, with the digestif-update $2.
artifacts_match() {
  local dir="$1" tool="$2" base url sum size got
  base="https://raw.githubusercontent.com/$(repo)/main/$channel_dir/"
  while IFS=$'\t' read -r url sum size; do
    case "$url" in
      http://* | https://*) ;;
      *) url="$base$url" ;;
    esac
    curl -fsSL --retry 2 -o "$dir/artifact" "$url" || unread "could not fetch $url"
    got="$("$tool" hash "$dir/artifact" | jq -r '"\(.sha256)\t\(.size)"')" ||
      unread "could not hash $url"
    [ "$got" = "$sum"$'\t'"$size" ] || not_offered "$url does not match its manifest"
    echo "release.sh: $url matches its manifest" >&2
  done < <(jq -r '.artifacts[] | [.url, .sha256, (.size | tostring)] | @tsv' "$dir/manifest.json")
}

# Copies the channel document $2, as release/index.json names it, to the file $3, from the channel
# laid out in $1: an https url as a node fetches it, a relative path from the directory.
channel_document() {
  local channel="$1" rel="$2" out="$3"
  case "$rel" in
    https://*) curl -fsSL --retry 2 -o "$out" "$rel" ;;
    /* | *..* | http://*) return 1 ;;
    *) cp "$channel/$rel" "$out" ;;
  esac
}

cmd_channel() {
  local version="" entry dir tool out
  while [ $# -gt 0 ]; do
    case "$1" in
      --version) [ $# -ge 2 ] || usage; version="${2#v}"; shift 2 ;;
      *) usage ;;
    esac
  done
  fetch
  scratch_dir
  dir="$scratch_path"
  channel_read "$dir/channel"
  if [ -z "$version" ]; then
    jq -r '[ .releases[].version ] | sort_by(split(".") | map(tonumber)) | last // empty' \
      "$dir/channel/index.json"
    return
  fi
  valid_version "$version" || die "$version is not MAJOR.MINOR.PATCH"
  entry="$(jq -r --arg v "$version" \
    'first(.releases[] | select(.version == $v) | [.manifest, .signatures] | @tsv) // empty' \
    "$dir/channel/index.json")"
  [ -n "$entry" ] || not_offered "main's $channel_dir/index.json does not list $version"
  channel_document "$dir/channel" "${entry%%$'\t'*}" "$dir/manifest.json" ||
    unread "could not read ${entry%%$'\t'*}"
  channel_document "$dir/channel" "${entry#*$'\t'}" "$dir/manifest.sig.json" ||
    unread "could not read ${entry#*$'\t'}"
  tool="$(update_tool "v$version" "$dir")" || unread "could not fetch a digestif-update to check $version with"
  signer_set_args "$dir"
  if ! out="$("$tool" verify "$dir/manifest.json" "$dir/manifest.sig.json" \
    ${channel_args[@]+"${channel_args[@]}"} --expect-version "$version" 2>&1)"; then
    printf '%s\n' "$out" >&2
    not_offered "the signatures of $version on main's $channel_dir/ do not verify"
  fi
  printf '%s\n' "$out" >&2
  artifacts_match "$dir" "$tool"
  echo "release.sh: main's $channel_dir/ offers $version, signed, every archive matching" >&2
  echo listed
}

# The one-entry feed a test node takes the version from (docs/releases.md, Test nodes).
cmd_feed() {
  local version="" out="" tag
  while [ $# -gt 0 ]; do
    case "$1" in
      --version) [ $# -ge 2 ] || usage; version="${2#v}"; shift 2 ;;
      --dir) [ $# -ge 2 ] || usage; out="$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  [ -n "$version" ] && [ -n "$out" ] || usage
  valid_version "$version" || die "$version is not MAJOR.MINOR.PATCH"
  tag="v$version"
  channel_read "$out"
  jq --arg v "$version" --arg m "$(asset_url "$tag" manifest.json)" \
    --arg s "$(asset_url "$tag" manifest.sig.json)" \
    '.releases = [ { version: $v, manifest: $m, signatures: $s } ]' "$out/index.json" \
    >"$out/index.json.next"
  mv "$out/index.json.next" "$out/index.json"
  echo "release.sh: the feed of $version in $out" >&2
}

# Publishing a relay release: the three steps are digestif-update's own (relay-publish), run with
# the digestif-update of the newest listed node version, so a version under review never checks
# itself.
cmd_relay_publish() {
  local version tag tool code=0
  version="$(version_option "$@")"
  tag="relay-v$version"
  fetch
  git -C "$root" rev-parse --verify --quiet "refs/tags/$tag" >/dev/null || die "there is no tag $tag"
  scratch_dir
  tool="$(update_tool "$tag" "$scratch_path")"
  "$tool" relay-publish "$version" --repo "$(repo)" || code=$?
  case "$code" in
    0) echo "$tag" ;;
    75) exit 75 ;;
    *) die "relay-publish of $tag failed" ;;
  esac
}

[ $# -ge 1 ] || usage
verb="$1"
shift
case "$verb" in
  build) cmd_build "$@" ;;
  build-state) cmd_build_state "$@" ;;
  changed) cmd_changed "$@" ;;
  signatures) cmd_signatures "$@" ;;
  candidate) cmd_candidate "$@" ;;
  test-nodes) cmd_test_nodes "$@" ;;
  publish) cmd_publish "$@" ;;
  channel) cmd_channel "$@" ;;
  feed) cmd_feed "$@" ;;
  drop) cmd_drop "$@" ;;
  relay) cmd_relay "$@" ;;
  relay-publish) cmd_relay_publish "$@" ;;
  -h | --help) usage ;;
  *) usage ;;
esac
