# Sourced, not run: how a Release run's jobs are read (docs/releases.md, A job no runner took), shared
# by ci/release-retry.sh and ci/release-settle.sh so the two never disagree about why a job ended.
# Both functions read through `gh api` and fail when a read fails, which is no answer about a job.

# Every job of run $2 in repository $1 as it last ran by attempt $3, one per line: id, status, conclusion
# (`none` before it has one) and name, tab-separated.
#
# An attempt lists the jobs it did not run again as copies: under new ids whose check runs carry no
# annotations, so why the job ended is lost, and some of them only after the attempt's first job has
# started. A copy completed before it was created, so it is dropped here and the attempt that ran the
# job answers for it. A skipped job is kept: GitHub can stamp one completed a second before it was
# created, and nothing reads why it ended.
#
# Prints nothing for an attempt that ran no job itself: one a newer push replaced while it was still
# pending ends that way, and the attempt before it says nothing about how this one ended.
attempt_jobs() {
  local all
  all="$(gh api --paginate "repos/$1/actions/runs/$2/jobs?filter=all&per_page=100" \
    --jq '.jobs[] | select(.conclusion == "skipped" or .completed_at == null or .completed_at >= .created_at)
          | [(.run_attempt // 1), .id, (.status // "completed"), (.conclusion // "none"), .name] | @tsv')" || return 1
  awk -F'\t' -v OFS='\t' -v upto="$3" '
    $1 + 0 > upto + 0 { next }
    $1 + 0 == upto + 0 { ran = 1 }
    !($5 in at) { order[++n] = $5 }
    !($5 in at) || $1 + 0 >= at[$5] { at[$5] = $1 + 0; line[$5] = $2 OFS $3 OFS $4 OFS $5 }
    END { if (ran) for (i = 1; i <= n; i++) print line[order[i]] }' <<<"$all"
}

# Why job $2 of repository $1 ended without passing, off its check run's annotations (a job's id is
# its check run's id):
#   no-runner    GitHub found no hosted runner for it
#   superseded   the other pool's job passed first, and the job that ends the slower one joined this
#                one's concurrency group (every such group is named pool-<run>-...)
#   other        anything else: it failed, timed out, or a person cancelled it
job_end() {
  local messages
  messages="$(gh api --paginate "repos/$1/check-runs/$2/annotations" --jq '.[].message')" || return 1
  if grep -qF 'was not acquired by Runner' <<<"$messages"; then
    echo no-runner
  elif grep -qF 'higher priority waiting request for pool-' <<<"$messages"; then
    echo superseded
  else
    echo other
  fi
}
