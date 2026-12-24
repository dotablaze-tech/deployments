#!/usr/bin/env bash
# Proposes one chart's prd image pin: one commit on chore/promote-<app>-prd that
# changes only image.tag in charts/<app>/values-prd.yaml, and its pull request.
#
# An open pull request that already proposes the pin and nothing else keeps its
# head commit, so its approval stays valid. Otherwise the commit is built on a
# staging branch and the promotion branch is moved onto it: resetting that
# branch to main first would leave the pull request with no commits, and GitHub
# closes those.
#
# Usage: bash tools/open-promotion-pr.sh <chart> <tag@sha256:digest>
# Env:   REPO, GH_TOKEN, RUN_URL; run from a checkout of main
# Exit codes: 0 = proposed, already proposed, or already live; other = failed.
set -euo pipefail

[ "$#" -eq 2 ] || { echo "usage: $(basename "$0") <chart> <tag@digest>" >&2; exit 2; }
app="$1" ref="$2"
: "${REPO:?}" "${RUN_URL:?}"

file="charts/${app}/values-prd.yaml"
branch="chore/promote-${app}-prd"
staging="${branch}-staging"
base_sha=$(git rev-parse HEAD)
title="chore(${app}): promote prd image tag to ${ref%%@*}"

prd_tag() {
  sed -n '/^image:/,/^[^[:space:]]/ s/^  tag:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' | head -1
}

# GitHub computes mergeability in the background and reports null until done.
conflicts() {
  local state
  for _ in 1 2 3 4 5; do
    state=$(gh api "repos/${REPO}/pulls/$1" --jq .mergeable)
    case "$state" in
      true) return 1 ;;
      false) return 0 ;;
    esac
    sleep "${MERGEABLE_WAIT:-3}"
  done
  echo "[${app}] GitHub has not said whether #$1 conflicts; leaving its commit alone."
  return 1
}

# Creates the branch at a commit, or moves it there.
set_branch() {
  if gh api "repos/${REPO}/git/ref/heads/$1" >/dev/null 2>&1; then
    gh api -X PATCH "repos/${REPO}/git/refs/heads/$1" -f sha="$2" -F force=true >/dev/null
  else
    gh api -X POST "repos/${REPO}/git/refs" -f ref="refs/heads/$1" -f sha="$2" >/dev/null
  fi
}

current=$(prd_tag < "$file")
if [ "$current" = "$ref" ]; then
  echo "[${app}] prd already pins ${ref}."
  exit 0
fi

work=$(mktemp -d)
cleanup() {
  rm -rf "$work"
  gh api -X DELETE "repos/${REPO}/git/refs/heads/${staging}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

pr=$(gh api "repos/${REPO}/pulls?state=open&base=main&head=${REPO%%/*}:${branch}" --jq '.[0].number // empty')
push=true
if [ -n "$pr" ]; then
  proposed=$(gh api "repos/${REPO}/contents/${file}?ref=${branch}" --jq .content | base64 -d | prd_tag)
  # The description promises a change to the tag alone, so a branch holding
  # anything more is rebuilt.
  size=$(gh api "repos/${REPO}/pulls/${pr}" --jq '"\(.changed_files) \(.additions) \(.deletions)"')
  if [ "$proposed" = "$ref" ] && [ "$size" = "1 1 1" ] && ! conflicts "$pr"; then
    # A run can move the branch and then fail to describe it.
    if [ "$(gh api "repos/${REPO}/pulls/${pr}" --jq .title)" = "$title" ] &&
      gh api "repos/${REPO}/pulls/${pr}" --jq .body | grep -F -- "$ref" >/dev/null; then
      echo "[${app}] pull request #${pr} already proposes ${ref}; leaving it alone."
      exit 0
    fi
    push=false
  fi
fi

if [ "$push" = true ]; then
  sed "/^image:/,/^[^[:space:]]/ s|^\(  tag:[[:space:]]*\).*|\1\"${ref}\"|" "$file" > "$work/after.yaml"
  removed=$(diff "$file" "$work/after.yaml" | grep '^<' || true)
  if [ "$(grep -c '^<' <<< "$removed")" -ne 1 ] || ! grep -q '^<   tag:' <<< "$removed"; then
    echo "::error::[${app}] expected exactly one changed line (the image tag) in ${file}."
    exit 1
  fi

  # Committing through the contents API makes GitHub sign the commit.
  set_branch "$staging" "$base_sha"
  commit=$(gh api -X PUT "repos/${REPO}/contents/${file}" \
    -f message="chore(${app}): promote prd image tag to ${ref%%@*}" \
    -f branch="$staging" \
    -f sha="$(git rev-parse "HEAD:${file}")" \
    -f content="$(base64 -w0 "$work/after.yaml")" --jq .commit.sha)
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::[${app}] GitHub returned no commit."; exit 1; }
  set_branch "$branch" "$commit"
  echo "[${app}] ${current} -> ${ref} on ${branch}."
fi

cat > "$work/body.md" <<BODY
## Why
Promote \`${app}\` in prd from \`${current}\` to \`${ref%%@*}\`, which is already running in non. Opened by [Promote PRD](${RUN_URL}).

## Needs attention
- \`${file}\`: \`image.tag\` is now \`${ref}\`, the tag's multi-arch index digest.

## Risk/rollout
Merging syncs prd through ArgoCD. To roll back, revert this PR.
BODY

if [ -n "$pr" ]; then
  gh api -X PATCH "repos/${REPO}/pulls/${pr}" -f title="$title" -F body=@"$work/body.md" >/dev/null
  echo "[${app}] pull request #${pr} now proposes ${ref}."
else
  gh pr create -R "$REPO" --base main --head "$branch" --title "$title" --body-file "$work/body.md"
fi
