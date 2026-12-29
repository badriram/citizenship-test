#!/bin/bash
# Turns the files check.py wrote into one pull request and one issue, updating the open ones.
# Never merges and never force-pushes. Upstream text only ever travels inside files.
#
# usage: publish.sh OUT_DIR     (in a checkout of main; needs GH_TOKEN and GITHUB_REPOSITORY)
set -euo pipefail

OUT=$(cd "$1" && pwd)
REPO=$GITHUB_REPOSITORY
OWNER=${REPO%%/*}
BRANCH=governors-update
FILE=data/governors.json
TITLE="Governor changes to review"
MAIN=$(git rev-parse HEAD)

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
remote_git() { git -c credential.helper= -c credential.helper='!gh auth git-credential' "$@"; }

# head=OWNER:BRANCH leaves out same-named branches in forks.
pulls() { gh api "repos/$REPO/pulls?head=$OWNER:$BRANCH&base=main&state=$1&sort=created&direction=desc" --jq "$2"; }

# Replaces a body only when it changed, so a quiet day sends nothing.
update_body() { # pulls|issues, number, file; succeeds when it made a change
  local now
  now=$(gh api "repos/$REPO/$1/$2" --jq .body | tr -d '\r') || exit 1
  [ "$now" != "$(cat "$3")" ] || return 1
  gh api -X PATCH "repos/$REPO/$1/$2" -F "body=@$3" --silent || exit 1
}

publish_pull_request() {
  local open tip closed reply
  open=$(pulls open '.[0].number // empty')
  tip=$(git ls-remote origin "refs/heads/$BRANCH" | cut -f1)
  [ -z "$tip" ] || git fetch -q origin "refs/heads/$BRANCH"

  if [ -n "$tip" ] && git show "$tip:$FILE" | cmp -s - "$OUT/governors.json"; then
    if [ -z "$open" ]; then
      closed=$(pulls closed '.[0] | select(.merged_at == null) | .head.sha // empty')
      if [ "$closed" = "$tip" ]; then
        echo "This proposal was closed without merging; not opening it again."
        return
      fi
    fi
  else
    if [ -n "$open" ]; then
      git checkout -q --detach "$tip"
      git merge -q -X theirs -m "Merge main" "$MAIN"
    else
      # Left over from an earlier pull request, or never had one.
      [ -z "$tip" ] || remote_git push -q origin --delete "$BRANCH"
      git checkout -q --detach "$MAIN"
    fi
    cp "$OUT/governors.json" "$FILE"
    git add "$FILE"
    git diff --cached --quiet || git commit -q -m "Update governors from Open States"
    remote_git push -q origin "HEAD:refs/heads/$BRANCH"
  fi

  if [ -n "$open" ]; then
    update_body pulls "$open" "$OUT/pr-body.md" || true
    echo "Pull request #$open is up to date."
  elif reply=$(gh api -X POST "repos/$REPO/pulls" -f title="Update governors from Open States" \
      -f head="$BRANCH" -f base=main -F "body=@$OUT/pr-body.md" --jq .html_url 2>&1); then
    echo "Opened $reply"
  elif grep -q "not permitted to create" <<<"$reply"; then
    # The repo setting "Allow GitHub Actions to create and approve pull requests" is off.
    echo "GitHub Actions may not open pull requests here; reporting the branch in the issue."
    {
      echo "**Changes are ready on a branch:** [open the pull request](https://github.com/$REPO/compare/main...$BRANCH?expand=1)."
      echo
      cat "$OUT/pr-body.md"
      if [ -s "$OUT/issue-body.md" ]; then printf '\n---\n\n'; cat "$OUT/issue-body.md"; fi
    } > "$OUT/combined.md"
    mv "$OUT/combined.md" "$OUT/issue-body.md"
  else
    echo "$reply" >&2
    return 1
  fi
}

publish_issue() {
  local number
  # Only an issue this workflow opened: anyone can open one with the same title.
  number=$(gh api "repos/$REPO/issues?state=open&creator=github-actions%5Bbot%5D&per_page=100" \
    --jq "[.[] | select(.pull_request == null and .title == \"$TITLE\")][0].number // empty")

  if [ ! -s "$OUT/issue-body.md" ]; then
    [ -n "$number" ] || return 0
    echo "The latest daily check found nothing left to look at. This issue can be closed." > "$OUT/issue-body.md"
  fi
  if [ -z "$number" ]; then
    gh api -X POST "repos/$REPO/issues" -f title="$TITLE" -F "body=@$OUT/issue-body.md" --jq .html_url
  elif update_body issues "$number" "$OUT/issue-body.md"; then
    # Editing a body notifies nobody; a comment does.
    gh api -X POST "repos/$REPO/issues/$number/comments" -f body="The list above changed." --silent
    echo "Updated issue #$number."
  fi
}

[ ! -f "$OUT/governors.json" ] || publish_pull_request
# Absent when Wikidata was unreachable and nothing else needs saying: leave the issue as it is.
[ ! -f "$OUT/issue-body.md" ] || publish_issue
