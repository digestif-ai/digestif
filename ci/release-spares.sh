#!/usr/bin/env bash
#
# Prints, as one line of JSON, the spares of a list of platforms (docs/releases.md, Two pools at
# once): each that names a retry_runner, asking that image's pool first and the platform's own on a
# retried attempt, so a platform's job and its spare never wait on one pool.
#
#   ci/release-spares.sh [PLATFORMS]   PLATFORMS is a JSON array; ci/platforms.json's by default

set -euo pipefail

platforms="${1:-$(jq -c .platforms "$(dirname "${BASH_SOURCE[0]}")/platforms.json")}"
jq -c '[ .[] | select(.retry_runner) | . + { runner: .retry_runner, retry_runner: .runner } ]' <<<"$platforms"
