#!/bin/bash
# Squash-merge an auto/<name> PR from update-packages.yml once its reviewer
# approved the current head, the PR is mergeable and every check on it is
# green, then start build-pkgs.yml, since a merge made with GITHUB_TOKEN does
# not trigger it.
#
# A k7-review check that ends action_required ("needs a human") counts as
# green when the reviewer's approval of the head came after it finished: that
# approval is the human it asked for. k7-review checks are judged from the
# checks API, where the app that made each run is known, so a run another app
# posts under a k7-review name blocks. A k7-review failure still blocks, and a
# waiver is recorded in a PR comment before the merge.
#
# The PR may change nothing outside pkgbuilds/<name>/, so an approval can't
# merge workflow or script changes that ride along on an auto/ branch.
#
#   merge-approved-update.sh <pr>
#
# REVIEWER is the one login whose approval counts (default beyera). SELF
# (required) names the workflow running this script, whose own check run on
# the head commit is ignored. DRY_RUN=1 checks everything but neither merges, dispatches nor
# comments.
set -euo pipefail

pr=${1:?usage: merge-approved-update.sh <pr>}
reviewer=${REVIEWER:-beyera}
self=${SELF:?SELF must name the workflow running this script}
dry=${DRY_RUN:-}
repo=${GITHUB_REPOSITORY:?}
base=main
build_context="update-packages / build"
review_app=k7-review

skip() {
  echo "::notice::#$pr: not merging, $1"
  exit 0
}

block() {
  echo "::error::#$pr: not merging, $1"
  if [[ -z $dry ]]; then
    gh pr comment "$pr" --body "Not merging this approval automatically: $1. Fix that and approve again, or merge by hand." >/dev/null
  fi
  exit 1
}

# shellcheck disable=SC2016 # jq, not shell
review_check='def review_check($app): .name == $app or (.name | startswith($app + "/"));'

pr_json() {
  gh pr view "$pr" --json state,isDraft,baseRefName,headRefName,headRefOid,headRepository,headRepositoryOwner,mergeable,statusCheckRollup,body
}

info=$(pr_json)
head=$(jq -r .headRefOid <<<"$info")

[[ $(jq -r .state <<<"$info") == OPEN ]] || skip "it is not open"
[[ $(jq -r .headRefName <<<"$info") == auto/* ]] || skip "the head branch is not auto/*"
[[ $(jq -r .baseRefName <<<"$info") == "$base" ]] || skip "it does not target $base"
[[ $(jq -r '"\(.headRepositoryOwner.login)/\(.headRepository.name)"' <<<"$info") == "$repo" ]] ||
  skip "the head branch lives outside $repo"

# The latest approve/request-changes verdict from the reviewer is what counts;
# plain comments don't override it.
verdict=$(gh api --paginate "repos/$repo/pulls/$pr/reviews" |
  jq -rs --arg who "$reviewer" '
    [.[][] | select(.user.login == $who and (.state == "APPROVED" or .state == "CHANGES_REQUESTED"))]
    | last // {} | "\(.state // "none") \(.commit_id // "-") \(.submitted_at // "-")"')
read -r state approved_sha approved_at <<<"$verdict"
[[ $state == APPROVED ]] || skip "$reviewer has not approved it (latest verdict: $state)"
[[ $approved_sha == "$head" ]] || block "$reviewer approved ${approved_sha:0:7}, but the branch has moved on to ${head:0:7}"
[[ $(jq -r .isDraft <<<"$info") == false ]] || block "it is a draft"

# propose-updates.sh only ever commits pkgbuilds/<name>/; anything else on the
# branch was pushed by someone else and needs a merge by hand.
name=$(jq -r '.headRefName | ltrimstr("auto/")' <<<"$info")
outside=$(gh api --paginate "repos/$repo/pulls/$pr/files?per_page=100" | jq -rs --arg dir "pkgbuilds/$name/" '
  [.[][] | .filename, (.previous_filename // empty)]
  | if length == 0 then "nothing" else map(select(startswith($dir) | not)) | join(", ") end') ||
  block "could not list the files it changes"
[[ -z $outside ]] || block "it must change only files under pkgbuilds/$name/, not $outside"

# mergeable is UNKNOWN until GitHub has computed it, and checks may still be
# finishing, so give both a few minutes.
for _ in $(seq 1 20); do
  mergeable=$(jq -r .mergeable <<<"$info")
  checks=$(jq -c --arg self "$self" --arg app "$review_app" "$review_check"'
    [.statusCheckRollup[]
     | select(.__typename != "CheckRun" or .workflowName != $self)
     | if .__typename == "CheckRun"
       then {name, done: (.status == "COMPLETED"), ok: (.conclusion | IN("SUCCESS", "NEUTRAL", "SKIPPED")),
             review: review_check($app)}
       else {name: .context, done: (.state != "PENDING" and .state != "EXPECTED"), ok: (.state == "SUCCESS"),
             review: false}
       end]' <<<"$info")
  pending=$(jq -r 'map(select(.done | not) | .name) | join(", ")' <<<"$checks")
  if [[ $mergeable != UNKNOWN && -z $pending ]]; then
    break
  fi
  echo "waiting (mergeable=$mergeable, pending: ${pending:-none})"
  sleep 30
  info=$(pr_json)
  [[ $(jq -r .headRefOid <<<"$info") == "$head" ]] || block "the branch moved while waiting for its checks"
done

[[ $mergeable == MERGEABLE ]] || block "GitHub reports it as $mergeable"
[[ -z $pending ]] || block "these checks are still running: $pending"

# Check runs under a k7-review name are judged here, from the checks API,
# which says which app made each run; the rollup doesn't. Each must come from
# the $review_app app and pass, or end action_required before the approval.
runs=$(gh api --paginate "repos/$repo/commits/$head/check-runs?per_page=100" | jq -cs --arg app "$review_app" "$review_check"'
  [.[].check_runs[] | select(review_check($app))
   | {name, app: .app.slug, status, conclusion, completed_at}]') ||
  block "could not read the k7-review check runs from the checks API"
missing=$(jq -r --argjson runs "$runs" '
  map(select(.review and (.name as $n | $runs | map(.name) | index($n) | not)) | .name) | unique | join(", ")' <<<"$checks")
[[ -z $missing ]] || block "the checks API has no run for $missing"
impostors=$(jq -r --arg app "$review_app" 'map(select(.app != $app) | "\(.name) (from \(.app))") | join(", ")' <<<"$runs")
[[ -z $impostors ]] || block "these checks use $review_app's name but come from another app: $impostors"
unfinished=$(jq -r 'map(select(.status != "completed") | .name) | join(", ")' <<<"$runs")
[[ -z $unfinished ]] || block "these checks are still running: $unfinished"
late=$(jq -r --arg at "$approved_at" '
  map(select(.conclusion == "action_required" and .completed_at >= $at) | .name) | join(", ")' <<<"$runs")
[[ -z $late ]] ||
  block "$late asked for a human after $reviewer approved, so read what it found and approve again"
failing=$(jq -r --argjson runs "$runs" '
  (map(select((.review | not) and (.ok | not)) | .name)
   + ($runs | map(select(.conclusion | IN("success", "neutral", "skipped", "action_required") | not) | .name)))
  | unique | join(", ")' <<<"$checks")
[[ -z $failing ]] || block "these checks did not pass: $failing"
waived=$(jq -r 'map(select(.conclusion == "action_required") | "`\(.name)` (finished \(.completed_at))") | join(", ")' <<<"$runs")
if [[ -n $waived ]]; then
  echo "#$pr: $waived asked for a human; $reviewer's approval at $approved_at came after"
fi

# PRs opened before propose-updates.sh started setting the build status only
# record the outcome in their body, so fall back to that for them.
if ! jq -e --arg c "$build_context" '.statusCheckRollup[] | select(.context == $c)' <<<"$info" >/dev/null; then
  grep -qF '| Build check | passed |' <<<"$(jq -r .body <<<"$info")" ||
    block "there is no passing \`$build_context\` status and the body doesn't say the build passed"
fi

echo "#$pr: approved by $reviewer at ${head:0:7}, mergeable, checks green: $(jq -r 'map(.name) | join(", ")' <<<"$checks")"
if [[ -n $dry ]]; then
  [[ -z $waived ]] || echo "dry run: would comment that the approval answers $waived"
  echo "dry run: would run gh pr merge $pr --squash --delete-branch --match-head-commit $head"
  echo "dry run: would run gh workflow run build-pkgs.yml --ref $base"
  exit 0
fi

if [[ -n $waived ]]; then
  gh pr comment "$pr" --body "Merging on @$reviewer's approval of ${head:0:7} at $approved_at, which came after $waived asked for a human. Every other check passed." >/dev/null
fi
# Approving several updates at once starts a run for each, and GitHub refuses
# a merge when another one has just moved the base. Try again after a pause.
for attempt in 1 2 3 4 5; do
  if output=$(gh pr merge "$pr" --squash --delete-branch --match-head-commit "$head" 2>&1); then
    break
  fi
  if [[ $output != *"Base branch was modified"* ]] || (( attempt == 5 )); then
    echo "$output" >&2
    exit 1
  fi
  echo "#$pr: the base moved during the merge, retrying (attempt $attempt)"
  sleep $(( attempt * 10 ))
done
gh workflow run build-pkgs.yml --ref "$base"
echo "merged #$pr and started build-pkgs.yml on $base"
