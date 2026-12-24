#!/usr/bin/env bash
#
# Prints the test-node jobs of the Release workflow as one line of JSON, its matrix
# (docs/releases.md, Test nodes): `test node <platform>` for every platform in ci/platforms.json,
# and `spare test node <platform>` for each that names a retry_runner. The spare asks that other
# image's pool first and the platform's own on a retried attempt, so the two never wait on one pool.
# `ci/release.sh test-nodes` reads the jobs by these names. A release.sh from before the spare
# matches only names starting `test node `, one per platform, so a spare's name must not start so.
#
#   ci/test-nodes.sh [PLATFORMS_JSON]

set -euo pipefail

jq -c '[ .platforms[]
  | . + { name: "test node \(.platform)" },
    (select(.retry_runner)
     | . + { name: "spare test node \(.platform)", runner: .retry_runner, retry_runner: .runner }) ]' \
  "${1:-$(dirname "${BASH_SOURCE[0]}")/platforms.json}"
