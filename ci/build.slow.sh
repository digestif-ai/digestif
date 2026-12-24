#!/usr/bin/env bash
#
# Builds and tests every piece of the repository that is present, from a clean clone, with
# nothing but the public toolchains: OCaml (opam, dune) for node/, Node.js (npm) for ui/ and
# conformance/, and jq and curl for the hosted install script's test.
#
# No step here calls a service. Code generated from spec/ is checked in, so a clone builds
# without regenerating it; see docs/development.md.
#
#   ci/build.slow.sh                          build and test everything present; ui/ builds first,
#                                             because the node embeds its build
#   DIGESTIF_INSTALL_DEPS=1 ci/build.slow.sh  first install node/'s opam dependencies into the
#                                             current switch (a fresh machine or CI image)
#
# ci-compile: ci/compile.sh
#
# TEST HEALTH (devops design DES-18577, "Every repository with CI"): node/'s dune suite runs
# through devops' templates/dune/ci/dune-test.sh, sourced from the running devops release
# (dev ci template), which reads the lists
# CI_TEST_LISTS names and leaves out every quarantined and slow spec, runs only the slow specs under
# CI_SLOW_SPECS=1, reruns a failed binary once (printing ci-flake: and ci-rerun: done), and leaves
# one JUnit report per case below. node/ci_alcotest/dune generates ci_alcotest.ml from the
# release's templates/dune/test/ci_alcotest.ml, and that is what every suite's run goes through. A spec is
# <binary>.<group>.<case>. With CI_TEST_LISTS unset nothing is left out, which is a run by hand.
# CI_SLOW_SPECS=1 builds what the node needs and runs node/'s slow specs and nothing else.
# CI_TEST_BINARIES names node/_build/ci-test-binaries, every binary the tree defines
# (ci/test-binaries.sh), so a listed spec of a deleted binary is reported `ci-lists: unknown`.
#
# PAGE BUDGET (ISS-41944): node/'s dune suite includes node/web/perf, which fails when a node page's
# p95 CPU time over a heavy-machine fixture is over 50ms or meaningfully over node/web/perf/baseline.json
# (docs/development.md, Page budget).
#
# ci-test-reports: node/_build/ci-test-reports/*.xml
# ci-test-lists: required
#
# `set -euo pipefail` is not style: a pipeline reports only its last command's status, so a
# swallowed failure would exit 0 and report a green build that measured nothing.

# The one keyword search box here, which `dev agent pr ready` does not judge; a search box written
# anywhere else is refused (devops `dev ci search-box`).
# ci-search-component: ui/src/lib/components/SearchInput.svelte
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# 75: a box whose devops release cannot name the template measured nothing.
ci_dune=$(dev ci template dune/ci/dune-test.sh) || exit 75
# shellcheck source=/dev/null
. "$ci_dune"

slow_only=false
[ "${CI_SLOW_SPECS:-}" != "1" ] || slow_only=true

step() { printf '\n==> %s\n' "$*"; }

# Refuses before dune runs when the switch lacks any of node/'s opam dependencies. dune
# itself would stop on the first library it cannot find, after building and running whatever
# does not need it, so the failure reads as a test run rather than as a machine that was
# never provisioned. `--show-actions` is opam's own plan for the root package, so it names
# every missing package and every system package (pkgconf) at once. `--check` is not used:
# with `--with-test` it also demands the test dependencies of every dependency.
require_node_deps() {
  local plan
  if ! plan="$(opam install "$root/node" --deps-only --with-test --show-actions 2>&1)"; then
    printf '%s\n' "$plan" >&2
    echo "ci/build.slow.sh: opam cannot solve node/'s dependencies in switch $(opam switch show)" >&2
    exit 1
  fi
  if grep -qx 'Nothing to do.' <<<"$plan"; then
    return 0
  fi
  {
    echo "ci/build.slow.sh: switch $(opam switch show) is missing node/'s opam dependencies:"
    printf '%s\n' "$plan" | sed -n '/^The following/,$p'
    echo
    echo "Install them into this switch, then re-run:"
    echo "  DIGESTIF_INSTALL_DEPS=1 ci/build.slow.sh"
  } >&2
  exit 1
}

build_node() {
  if ! command -v dune >/dev/null 2>&1 && command -v opam >/dev/null 2>&1; then
    eval "$(opam env)"
  fi
  if ! command -v dune >/dev/null 2>&1; then
    echo "ci/build.slow.sh: dune not found; install opam and run: opam install ./node --deps-only --with-test" >&2
    exit 1
  fi
  if [ "${DIGESTIF_INSTALL_DEPS:-0}" = "1" ]; then
    step "node: opam install --deps-only"
    # unsafe-yes lets opam install the system packages a dependency declares (pkgconf for
    # conf-sqlite3) rather than stop and ask; plain --yes refuses them.
    opam install "$root/node" --deps-only --with-test --yes --confirm-level=unsafe-yes
  fi
  if command -v opam >/dev/null 2>&1; then
    require_node_deps
  fi
  step "node: dune build @install"
  (cd "$root/node" && dune build @install)
  step "node: the Test Health binaries the tree defines (CI_TEST_BINARIES)"
  write_test_binaries
  step "node: dune build @runtest, through dune-test.sh"
  (cd "$root/node" && ci_dune_test _build/ci-test-reports dune build @runtest)
  check_test_binaries
}

# CI_TEST_BINARIES names a file listing every binary the tree defines (ci/test-binaries.sh), so
# dune-test.sh reports a listed spec of a deleted binary as `ci-lists: unknown` rather than
# skipping it as one dune did not rerun. Without it a quarantined or slow row of a deleted binary
# stays listed for good.
write_test_binaries() {
  mkdir -p "$root/node/_build"
  CI_TEST_BINARIES="$root/node/_build/ci-test-binaries"
  bash "$root/ci/test-binaries.sh" "$root/node" >"$CI_TEST_BINARIES"
  if [ ! -s "$CI_TEST_BINARIES" ]; then
    echo "ci/build.slow.sh: ci/test-binaries.sh found no Test Health binary under node/" >&2
    exit 1
  fi
  export CI_TEST_BINARIES
}

# Every binary that wrote specs in this run must be in the list: one the list missed would have
# its rows called gone on every run dune reused its verdict.
check_test_binaries() {
  local f bin missing=0
  for f in "$root/node/_build/ci-test-reports/.ci-specs"/*; do
    [ -f "$f" ] || continue
    bin="$(basename "$f")"
    if ! grep -qxF -- "$bin" "$CI_TEST_BINARIES"; then
      echo "ci/build.slow.sh: binary $bin wrote specs but ci/test-binaries.sh does not list it" >&2
      missing=1
    fi
  done
  [ "$missing" = "0" ] || exit 1
}

build_ui() {
  if [ "$slow_only" = "true" ]; then
    step "ui: npm ci, build (CI_SLOW_SPECS=1: the node embeds it; its checks are not slow specs)"
    (cd "$root/ui" && npm ci && npm run build)
    return 0
  fi
  step "ui: npm ci, check, test, build"
  (cd "$root/ui" && npm ci && npm run check && npm test && npm run build)
}

# Before anything slow: no ci/*.sh pipes into a reader that stops before its input ends (head,
# grep -q, grep -m), whose producer's broken pipe fails the pipeline under pipefail
# (ci/pipe-readers.sh).
if [ "$slow_only" = "false" ]; then
  step "ci: no pipe into a reader that stops early"
  bash "$root/ci/pipe-readers-test.sh"
  step "ci: the Test Health binary list"
  bash "$root/ci/test-binaries-test.sh"
fi

# The UI first: the node embeds ui/build in its binary, read from node/web/ui (node/web/dune).
if [ -f "$root/ui/package.json" ]; then
  build_ui
  step "ui: copy ui/build to node/web/ui for the node to embed"
  rm -rf "$root/node/web/ui"
  cp -R "$root/ui/build" "$root/node/web/ui"
else
  step "ui: no ui/package.json yet, skipped"
fi

build_node

# CI_SLOW_SPECS=1 is the slow run: node/'s slow specs ran above, and nothing below is one.
if [ "$slow_only" = "true" ]; then
  step "ok (CI_SLOW_SPECS=1: node/'s slow specs only)"
  exit 0
fi

# The UI's Playwright suite, twice: against vite dev and the mock node, then against the node built
# above through `digestif demo` (ui/playwright/against-node.sh). The mock run alone cannot catch a
# node or demo change that breaks a screen, since the mock answers in the node's place. The node run
# includes new-member.spec.ts, a new member end to end, which plays the agent through the digestif CLI. Both runs
# share one free port for vite, so two builds on one machine never meet on the default.
# Each run goes through ui/playwright/run.sh, which exits 75 when every test that failed did so on the
# machine (a host network change Chromium aborted every request on, ui/playwright/faults.ts), so the
# build reports an infrastructure fault rather than a red; any other failure fails the build.
free_port() {
  node -e "const s=require('net').createServer();s.listen(0,'127.0.0.1',()=>{console.log(s.address().port);s.close()})"
}

ui_e2e() {
  # The suite's projects are Desktop Chrome and Pixel 7, both Chromium. A no-op when the browser
  # this @playwright/test version pins is already installed.
  step "ui: playwright install chromium"
  (cd "$root/ui" && npx playwright install chromium)
  local port
  port="${PORT:-$(free_port)}"
  step "ui: playwright against the mock node (port $port)"
  PORT="$port" bash "$root/ui/playwright/run.sh"
  step "ui: playwright against digestif demo (port $port)"
  PORT="$port" DIGESTIF_BIN="$root/node/_build/default/bin/main.exe" \
    bash "$root/ui/playwright/against-node.sh"
}

if [ -f "$root/ui/package.json" ]; then
  ui_e2e
fi

build_conformance() {
  step "conformance: npm ci, check, self-test"
  (cd "$root/conformance" && npm ci && npm run check && npm test)
}

# The node cases against the OCaml node built above, through its `conformance sync` adapter
# (conformance/README.md, The node adapter contract). The runner splits --node on whitespace, so
# the binary's path must hold none. A case that fails means the node or the README's merge-order
# rule is wrong; docs/protocol.md settles which.
node_conformance() {
  local digestif="$root/node/_build/install/default/bin/digestif"
  step "conformance: node cases against $digestif"
  case "$digestif" in
    *[[:space:]]*)
      echo "ci/build.slow.sh: $digestif contains whitespace, which the node adapter command cannot carry" >&2
      exit 1
      ;;
  esac
  (cd "$root/conformance" && node bin/digestif-conformance.ts node --node "$digestif conformance")
  # Two nodes of this binary through two fake relays with the read behavior on both: a note on one is
  # answered on the other within the budgets, and a flagged message raises one ask
  # (behaviors/test/e2e.test.ts). It skips itself without DIGESTIF_BIN, so `npm test` in behaviors/
  # needs no binary; Node runs the .ts files as they are, so no npm install is needed first.
  step "behaviors: two nodes through two fake relays (end to end)"
  (cd "$root/behaviors" && DIGESTIF_BIN="$digestif" node --test test/e2e.test.ts)
}

if [ -f "$root/conformance/package.json" ]; then
  build_conformance
  node_conformance
else
  step "conformance: no conformance/package.json yet, skipped"
fi

# The reference behaviors (behaviors/README.md): typecheck, lint and tests, no network.
build_behaviors() {
  step "behaviors: npm ci, check, test"
  (cd "$root/behaviors" && npm ci && npm run check && npm test)
}

if [ -f "$root/behaviors/package.json" ]; then
  build_behaviors
else
  step "behaviors: no behaviors/package.json yet, skipped"
fi

# The hosted install script (ci/install-hosted.sh.in) under POSIX sh, against a fake release.
step "install: the hosted install script"
command -v jq >/dev/null 2>&1 || {
  echo "ci/build.slow.sh: jq not found; the hosted install script's test needs it" >&2
  exit 1
}
bash "$root/ci/install-hosted-test.sh"

# The time limit and the retry of a container image's pull (ci/pull-image.sh), against a fake docker.
step "release: the pull of a container image"
bash "$root/ci/pull-image-test.sh"

# Which failed Release runs are re-run for lack of a hosted runner (ci/release-retry.sh), against a
# fake gh.
step "release: the retry of a job no runner took"
bash "$root/ci/release-retry-test.sh"

# Which of two pools' jobs a version takes and what fails it (ci/release-settle.sh), against a fake gh.
step "release: settling two pools' jobs"
bash "$root/ci/release-settle-test.sh"

# Which test nodes a version runs on and what their run says (ci/test-nodes.sh, ci/release.sh
# test-nodes), against a scratch repository and a fake gh.
step "release: the test nodes of a version"
bash "$root/ci/test-nodes-test.sh"

# What's new: the changelog.json a release carries (ci/changelog.sh), against a fixture repository.
step "release: the changelog a release carries"
bash "$root/ci/changelog-test.sh"

# The channel ci/release.sh writes and reads: release/ on main, the branch's take-backs, the trim,
# and the ledger in the tag, against a scratch repository with a local origin and a fake gh.
step "release: the release list on main"
bash "$root/ci/release-channel-test.sh"

# The relay line's tagging (ci/release.sh relay) and its migration check, against a scratch
# repository with a local origin.
step "relay release: tagging and the migration check"
bash "$root/ci/relay-release-test.sh"

# The relay: typecheck and lint, vitest inside workerd, then the conformance suite's relay cases
# against two `wrangler dev` instances (relay/README.md). Everything runs locally; no step calls
# Cloudflare.
build_relay() {
  # relay/app is generated and ignored: scripts/app.sh fills it from ui/build (built above) or the
  # placeholder, and the npm scripts below run it again before each Worker starts.
  step "relay: fill relay/app with the phone app the Worker serves under /app/"
  bash "$root/relay/scripts/app.sh"
  step "relay: npm ci, check, test, conformance"
  (cd "$root/relay" && npm ci && npm run check && npm test && npm run conformance)
  # The same suite with the store swapped for a circle's SQLite Durable Object behind the D1-shaped
  # adapter (src/store.ts; relay/spike, DIG-319), so the adapter stays able to stand in for D1.
  step "relay: the suite against the Durable Object store"
  (cd "$root/relay" && npx tsc -p spike/tsconfig.json && npx vitest run --config vitest.do.config.ts)
  # The relay release build's own path (.github/workflows/relay-release.yml), rehearsed on every
  # change so a pull request learns of a break before a relay tag does: the migrations are
  # additive, the bundle packs (ci/relay-bundle.sh refuses a module built from a file
  # ci/relay-release-paths does not cover), and the conformance suite passes against the packed
  # module rather than the source.
  step "relay: every relay migration since the newest relay tag is additive"
  bash "$root/ci/relay-migrations.sh"
  step "relay: pack a rehearsal bundle and run the conformance suite against it"
  local rehearsal
  rehearsal="$(mktemp -d)"
  bash "$root/ci/relay-bundle.sh" --version 0.0.1 --out "$rehearsal" --allow-placeholder >/dev/null
  mkdir -p "$rehearsal/unpacked"
  tar -xzf "$rehearsal/digestif-relay-0.0.1.tar.gz" -C "$rehearsal/unpacked"
  (cd "$root/relay" && node scripts/conformance.ts --bundle "$rehearsal/unpacked")
  rm -rf "$rehearsal"
  # scripts/deploy.sh --release against a scratch channel, signed by throwaway keys and checked
  # with the digestif-update built above (relay/README.md "Operations", Break glass).
  step "relay: deploy.sh --release, against a scratch channel"
  bash "$root/ci/relay-deploy-test.sh" "$root/node/_build/install/default/bin/digestif-update"
}

if [ -f "$root/relay/package.json" ]; then
  build_relay
else
  step "relay: no relay/package.json yet, skipped"
fi

step "ok"
