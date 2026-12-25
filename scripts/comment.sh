#!/usr/bin/env bash
# The comment poster (comment/action.yml), for a workflow_run workflow: posts the comment a pull
# request's run wrote but couldn't post (a fork's pull request gets a read-only token), from the
# artifact the action uploaded with `comment-artifact: true`.
#
# The artifact is untrusted: a fork's pull request runs the fork's own workflow, which can upload
# anything under that name. So nothing in it is run or decides where the comment goes:
#   - the pull request is looked up from the triggering run (its branch and commit, as GitHub
#     reports them), and must still be open at that commit (a stale run posts nothing);
#   - the artifact's `pr` must name that pull request, or nothing is posted;
#   - the body is read as text, capped in size, and must have the comment's shape: the marker, the
#     headline (numbers; file names only in a code span), the uncovered-functions line, and a link
#     to the triggering run only: no Markdown of the artifact's own;
#   - post_comment (report.sh) does the rest exactly as a run that can write: it updates the token's
#     own marker comment, else creates one, and leaves the comment alone if the head moved.
set -euo pipefail
# shellcheck source=scripts/report.sh
. "$(dirname "$0")/report.sh"

MAX_BODY=4096   # render_comment writes a few hundred bytes
skip() { echo "Auryn test impact comment: $1"; exit 0; }
refuse() { echo "::error::Auryn test impact comment: $1"; exit 1; }

[ "${GITHUB_EVENT_NAME:-}" = workflow_run ] || refuse "runs on workflow_run only (this is ${GITHUB_EVENT_NAME:-no event})."
ev=$GITHUB_EVENT_PATH
[ "$(jq -r '.workflow_run.event' "$ev")" = pull_request ] || skip "the run wasn't for a pull request: nothing to post."
run_id=$(jq -r '.workflow_run.id' "$ev")
sha=$(jq -r '.workflow_run.head_sha' "$ev")
repo_id=$(jq -r '.workflow_run.repository.id' "$ev")
api="$GITHUB_API_URL/repos/$GITHUB_REPOSITORY"
run_url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$run_id"   # as run.sh links it
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
get() {  # url [curl args...] -> the HTTP status; the response in $work/r
  local url=$1; shift
  curl -sS --connect-timeout 10 --max-time 60 -o "$work/r" -w '%{http_code}' -H "Authorization: Bearer $TOKEN" \
    -H "Accept: application/vnd.github+json" "$@" "$url" 2>/dev/null || echo 000
}

# The artifact: none when the run posted the comment itself (or wrote none)
code=$(get "$api/actions/runs/$run_id/artifacts?per_page=100&name=$(jq -rn --arg a "$ARTIFACT" '$a | @uri')")
[ "$code" = 200 ] || refuse "can't list run $run_id's artifacts (HTTP $code; needs 'actions: read')."
art=$(jq -c --arg a "$ARTIFACT" '[.artifacts[] | select(.name == $a and (.expired | not))][0] // empty' "$work/r")
[ -n "$art" ] || skip "run $run_id left no comment to post (it posted its own, or wrote none)."
[ "$(jq '.size_in_bytes' <<<"$art")" -le 65536 ] || refuse "the artifact is too large for a comment."
code=$(get "$(jq -r .archive_download_url <<<"$art")" -L)   # curl drops the token on the redirect to storage
[ "$code" = 200 ] || refuse "can't download the artifact (HTTP $code)."
mv "$work/r" "$work/a.zip"
# exactly the two files the action writes; read, never extracted
[ "$(unzip -Z1 "$work/a.zip" 2>/dev/null | LC_ALL=C sort | tr '\n' ' ')" = "comment.md pr " ] ||
  refuse "the artifact doesn't hold just comment.md and pr."
pr=$(unzip -p "$work/a.zip" pr 2>/dev/null | head -c 32 || true)
pr=$(tr -d '[:space:]' <<<"$pr")
[[ "$pr" =~ ^[1-9][0-9]{0,9}$ ]] || refuse "the artifact's pr isn't a pull request number."
body=$(unzip -p "$work/a.zip" comment.md 2>/dev/null | head -c $((MAX_BODY + 1)) || true)
[ "${#body}" -le "$MAX_BODY" ] || refuse "the comment is longer than $MAX_BODY bytes."
# printable text, tabs and newlines only: a carriage return or another control character could end a
# code span early (render_comment writes none: it turns a file name's line breaks into spaces)
[ -z "$(LC_ALL=C tr -d '\t\n\040-\176\200-\377' <<<"$body")" ] || refuse "the comment holds control characters."

# The pull requests the run was for, as label.yml finds them: open, still at the run's commit. A
# fork's run lists none, so they're looked up by its head branch.
listed=$(jq -r --argjson r "$repo_id" --arg s "$sha" \
  '.workflow_run.pull_requests // [] | .[] | select(.base.repo.id == $r and .head.sha == $s) | .number' "$ev")
prs=()
if [ -n "$listed" ]; then
  for n in $listed; do
    code=$(get "$api/pulls/$n")
    [ "$code" = 200 ] || refuse "can't read pull request #$n (HTTP $code)."
    jq -e --arg s "$sha" '.state == "open" and .head.sha == $s' "$work/r" >/dev/null && prs+=("$n")
  done
else
  head=$(jq -r '"\(.workflow_run.head_repository.owner.login):\(.workflow_run.head_branch)" | @uri' "$ev")
  page=1
  while :; do
    code=$(get "$api/pulls?state=open&per_page=100&page=$page&head=$head")
    [ "$code" = 200 ] || refuse "can't list the open pull requests (HTTP $code)."
    while IFS= read -r n; do prs+=("$n"); done < <(jq -r --arg s "$sha" '.[] | select(.head.sha == $s) | .number' "$work/r")
    [ "$(jq length "$work/r")" -lt 100 ] && break
    page=$((page + 1))
  done
fi
[ ${#prs[@]} -gt 0 ] || skip "no open pull request is at ${sha} any more (a newer push): its own run comments."
# One branch at one commit can head two pull requests (to two base branches); the run doesn't say
# which it was for, and the artifact can't be trusted to: post to neither.
[ ${#prs[@]} -eq 1 ] || skip "pull requests #${prs[*]} are all at $sha: which one run $run_id was for is unknown, so nothing posted."
[ "${prs[0]}" = "$pr" ] || refuse "the artifact names pull request #$pr, but run $run_id was for #${prs[0]}: nothing posted."

# The comment's shape (render_comment): the marker, the headline (headline short: numbers, and a
# changed file's name only inside a code span, where Markdown is inert), then blank lines, the
# uncovered-functions count, and the link, which must be the triggering run's. No other text.
num='[0-9]{1,3}(,[0-9]{3})*' span='`[^`]*`'
headline_re="^\*\*Auryn test impact:\*\* (All tests selected \(whole suite: $span\)?|$num tests selected \(no test coverage recorded yet\)|$num / $num tests selected( \(whole suite: $span\)?)?)$"
n=0 link=0
while IFS= read -r line; do
  n=$((n + 1))
  case $n in
    1) [ "$line" = "$COMMENT_MARKER" ] || refuse "the comment doesn't start with the marker." ;;
    2) [[ ${#line} -le 400 && "$line" =~ $headline_re ]] || refuse "line 2 isn't the comment's headline." ;;
    *) [ "$link" = 0 ] || refuse "line $n follows the link, the comment's last line."
       if [ "$line" = "[Details →]($run_url)" ]; then link=1
       else [ -z "$line" ] || [[ "$line" =~ ^[0-9]{1,9}\ changed\ functions?\ run\ by\ no\ known\ test\.$ ]] ||
         refuse "line $n isn't part of the comment (a link must be to run $run_id)."; fi ;;
  esac
done <<<"$body"
[ "$link" = 1 ] || refuse "the comment doesn't end with the link to run $run_id."

PR=$pr PR_HEAD_SHA=$sha post_comment "$body"
