#!/usr/bin/env bash
# Runs the workflow's "Open promotion pull requests" step against a throwaway
# git remote. The faked gh closes a pull request whose head holds no commit of
# its own, as GitHub does.
# Needs git 2.38+, jq and yq. WORKFLOW_ROOT picks another checkout to test.
set -uo pipefail

ROOT="${WORKFLOW_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export REMOTE="$T/remote.git" PRS="$T/prs" LOG="$T/log"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
PASS=0
FAIL=0
assert_eq() {
  if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"
  else FAIL=$((FAIL + 1)); printf 'FAIL %s\n     expected %s, got %s\n' "$1" "$3" "$2"; fi
}

mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
g() { git --git-dir="$REMOTE" "$@"; }
method=GET path="" jq_expr="." head="" title="" bodyfile=""
declare -A f=()
cmd="$1 ${2:-}"
if [ "$1" = api ]; then shift; else shift 2; fi
while [ "$#" -gt 0 ]; do
  case "$1" in
    -X) method=$2; shift 2 ;;
    -f) f[${2%%=*}]=${2#*=}; shift 2 ;;
    -F) v=${2#*=}; case "$v" in @*) v=$(cat "${v#@}") ;; esac; f[${2%%=*}]=$v; shift 2 ;;
    --jq) jq_expr=$2; shift 2 ;;
    --head) head=$2; shift 2 ;;
    --title) title=$2; shift 2 ;;
    --body-file) bodyfile=$2; shift 2 ;;
    -R | --base | --state | --json) shift 2 ;;
    *) path=$1; shift ;;
  esac
done
out() { jq -r "$jq_expr"; }
# Closes pull requests left with nothing that main lacks.
sweep() {
  local p
  for p in "$PRS"/*; do
    [ -e "$p" ] || continue
    [ "$(cat "$p/state")" = open ] || continue
    if g merge-base --is-ancestor "refs/heads/$(cat "$p/head")" refs/heads/main; then
      echo closed > "$p/state"
    fi
  done
}
open_prs() {
  local p
  for p in "$PRS"/*; do
    [ -e "$p" ] || continue
    if [ "$(cat "$p/state")" = open ] && [ "$(cat "$p/head")" = "$1" ]; then basename "$p"; fi
  done
}
numbers() { jq -Rs 'split("\n") | map(select(. != "") | {number: tonumber})' | out; }
case "$cmd" in
  "pr list") open_prs "$head" | numbers; exit ;;
  "pr create")
    n=$(($(find "$PRS" -mindepth 1 -maxdepth 1 | wc -l) + 1))
    mkdir "$PRS/$n"
    echo open > "$PRS/$n/state"; echo "$head" > "$PRS/$n/head"
    echo "$title" > "$PRS/$n/title"; cat "$bodyfile" > "$PRS/$n/body"
    exit ;;
esac
path=${path#repos/org/repo/}
case "$method $path" in
  "GET git/ref/heads/"*)
    sha=$(g rev-parse -q --verify "refs/heads/${path#git/ref/heads/}") || exit 1
    echo "{\"object\":{\"sha\":\"$sha\"}}" | out ;;
  "POST git/refs") g update-ref "${f[ref]}" "${f[sha]}" ""; echo "ref ${f[ref]} ${f[sha]}" >> "$LOG"; sweep ;;
  "PATCH git/refs/"*) g update-ref "${path#git/}" "${f[sha]}"; echo "ref ${path#git/} ${f[sha]}" >> "$LOG"; sweep ;;
  "DELETE git/refs/"*) g rev-parse -q --verify "${path#git/}" >/dev/null || exit 1; g update-ref -d "${path#git/}" ;;
  "GET contents/"*"?ref="*)
    file=${path#contents/}; file=${file%\?*}
    blob=$(g rev-parse "refs/heads/${path##*ref=}:$file")
    jq -n --arg sha "$blob" --arg content "$(g cat-file blob "$blob" | base64 -w0)" '{sha: $sha, content: $content}' | out ;;
  "PUT contents/"*)
    [ -z "${FAIL_PUT:-}" ] || exit 1
    file=${path#contents/} ref="refs/heads/${f[branch]}"
    [ "$(g rev-parse "$ref:$file")" = "${f[sha]}" ] || exit 1
    export GIT_INDEX_FILE="$REMOTE/fake.index"
    g read-tree "$ref"
    blob=$(printf '%s' "${f[content]}" | base64 -d | g hash-object -w --stdin)
    g update-index --cacheinfo "100644,$blob,$file"
    commit=$(g commit-tree "$(g write-tree)" -p "$ref" -m "${f[message]} $RANDOM$RANDOM")
    g update-ref "$ref" "$commit"; sweep
    echo "{\"commit\":{\"sha\":\"$commit\"}}" | out ;;
  "GET pulls?"*) open_prs "${path##*head=org:}" | numbers ;;
  "GET pulls/"*)
    p="$PRS/${path#pulls/}"
    mergeable=true
    g merge-tree --write-tree refs/heads/main "refs/heads/$(cat "$p/head")" >/dev/null || mergeable=false
    [ -z "${MERGEABLE_UNKNOWN:-}" ] || mergeable=null
    read -r files adds dels < <(g diff --numstat "refs/heads/main...refs/heads/$(cat "$p/head")" |
      awk '{ a += $1; d += $2 } END { print NR, a + 0, d + 0 }')
    jq -n --arg title "$(cat "$p/title")" --arg body "$(cat "$p/body")" --argjson m "$mergeable" \
      --argjson files "$files" --argjson adds "$adds" --argjson dels "$dels" \
      '{title: $title, body: $body, mergeable: $m, changed_files: $files, additions: $adds, deletions: $dels}' | out ;;
  "PATCH pulls/"*)
    p="$PRS/${path#pulls/}"
    echo "${f[title]}" > "$p/title"; echo "${f[body]}" > "$p/body" ;;
  *) echo "unfaked: $method $path" >&2; exit 1 ;;
esac
GH
chmod +x "$T/bin/gh"

digest() { printf 'sha256:%064d' "$1"; }
OLD="1.0.0@$(digest 1)"
MID="1.0.1@$(digest 2)"
NEW="1.0.2@$(digest 3)"
values() { printf 'image:\n  tag: "%s"\nreplicas: %s\n' "$1" "${2:-1}"; }

# A fresh remote whose main pins OLD for two apps.
reset() {
  rm -rf "$REMOTE" "$PRS" "$T/seed"; mkdir -p "$PRS"; : > "$LOG"
  git init -q --bare -b main "$REMOTE"
  git init -q -b main "$T/seed"
  for app in api web; do
    mkdir -p "$T/seed/charts/$app"
    values "$OLD" > "$T/seed/charts/$app/values-prd.yaml"
  done
  [ ! -d "$ROOT/tools" ] || cp -r "$ROOT/tools" "$T/seed/tools"
  git -C "$T/seed" add -A
  git -C "$T/seed" commit -qm fixture
  git -C "$T/seed" push -q "$REMOTE" main
}

# Commits new content for a file on main.
on_main() {
  printf '%s\n' "$2" > "$T/seed/$1"
  git -C "$T/seed" commit -qam change
  git -C "$T/seed" push -q "$REMOTE" main
}

# Runs the step on a fresh checkout of main; arguments are "app ref" candidates.
run() {
  rm -rf "$T/checkout"
  git clone -q "$REMOTE" "$T/checkout"
  : > "$T/checkout/candidates.txt"
  [ "$#" -eq 0 ] || printf '%s\n' "$@" > "$T/checkout/candidates.txt"
  yq -r '.jobs.promote.steps[] | select(.name == "Open promotion pull requests") | .run' \
    "$ROOT/.github/workflows/promote-prd.yml" > "$T/step.sh"
  (cd "$T/checkout" && PATH="$T/bin:$PATH" REPO=org/repo GH_TOKEN=x RUN_URL=url MERGEABLE_WAIT=0 \
    bash -e "$T/step.sh") > "$T/out" 2>&1
}

head_of() { git --git-dir="$REMOTE" rev-parse "refs/heads/chore/promote-$1-prd"; }
parent_of() { git --git-dir="$REMOTE" rev-parse "$(head_of "$1")^"; }
main_head() { git --git-dir="$REMOTE" rev-parse main; }
pin_of() { git --git-dir="$REMOTE" show "chore/promote-$1-prd:charts/$1/values-prd.yaml" | sed -n 's/^  tag: "\(.*\)"/\1/p'; }
open_numbers() {
  local p
  for p in "$PRS"/*; do
    [ -e "$p" ] && [ "$(cat "$p/state")" = open ] && basename "$p"
  done | tr '\n' ' '
}
moves() { grep -c "^ref refs/heads/chore/promote-$1-prd " "$LOG"; }

echo "# a release of one app, with another app's PR open"
reset
run "web $MID"
head=$(head_of web)
on_main charts/api/values-prd.yaml "$(values "$OLD" 2)"
: > "$LOG"
run "api $NEW" "web $MID"
assert_eq "other app: step succeeds" "$?" 0
assert_eq "other app: its PR stays open beside the new one" "$(open_numbers)" "1 2 "
assert_eq "other app: its head commit is unchanged, though behind main" "$(head_of web)" "$head"
assert_eq "other app: its branch never moves" "$(moves web)" 0

echo "# a new pin for an open PR"
: > "$LOG"
run "web $NEW"
assert_eq "new pin: same PR stays open" "$(open_numbers)" "1 2 "
assert_eq "new pin: branch moves once" "$(moves web)" 1
assert_eq "new pin: proposes it" "$(pin_of web)" "$NEW"
assert_eq "new pin: title follows" "$(cat "$PRS/1/title")" "chore(web): promote prd image tag to 1.0.2"
assert_eq "new pin: one commit on current main" "$(parent_of web)" "$(main_head)"
assert_eq "new pin: no staging branch left" \
  "$(git --git-dir="$REMOTE" for-each-ref --format='%(refname)' 'refs/heads/chore/*-staging')" ""

echo "# downgrade"
run "web $MID"
assert_eq "downgrade: same PR proposes the older pin" "$(open_numbers)$(pin_of web)" "1 2 $MID"

echo "# same tag, new digest"
run "web 1.0.1@$(digest 9)"
assert_eq "new digest: same PR, new pin" "$(open_numbers)$(pin_of web)" "1 2 1.0.1@$(digest 9)"

echo "# open PR that conflicts with main"
reset
run "web $NEW"
on_main charts/web/values-prd.yaml "$(values "$MID")"
head=$(head_of web)
MERGEABLE_UNKNOWN=1 run "web $NEW"
assert_eq "mergeability unknown: commit is left alone" "$(head_of web)" "$head"
: > "$LOG"
run "web $NEW"
assert_eq "conflict: same PR stays open" "$(open_numbers)" "1 "
assert_eq "conflict: branch moves once" "$(moves web)" 1
assert_eq "conflict: rebuilt on current main" "$(parent_of web)" "$(main_head)"

echo "# open PR holding more than the pin"
reset
run "web $NEW"
git clone -q -b chore/promote-web-prd "$REMOTE" "$T/edit"
echo "extra: true" >> "$T/edit/charts/web/values-prd.yaml"
git -C "$T/edit" commit -qam edit
git -C "$T/edit" push -q origin HEAD
rm -rf "$T/edit"
: > "$LOG"
run "web $NEW"
assert_eq "extra change: same PR stays open" "$(open_numbers)" "1 "
assert_eq "extra change: rebuilt with the pin alone" "$(moves web)$(parent_of web)" "1$(main_head)"

echo "# leftover branch without an open PR"
reset
run "web $MID"
echo closed > "$PRS/1/state"
: > "$LOG"
run "web $NEW"
assert_eq "leftover: opens a new PR" "$(open_numbers)$(pin_of web)" "2 $NEW"
assert_eq "leftover: branch moves once" "$(moves web)" 1

echo "# pin already on main"
reset
: > "$LOG"
run "web $OLD"
assert_eq "live pin: succeeds" "$?" 0
assert_eq "live pin: no branch or PR" "$(cat "$LOG")$(open_numbers)" ""

echo "# failures"
reset
run "web $MID"
head=$(head_of web)
FAIL_PUT=1 run "web $NEW"
assert_eq "commit fails: step fails" "$?" 1
assert_eq "commit fails: the open PR is untouched" "$(open_numbers)$(head_of web)" "1 $head"
FAIL_PUT=1 run "web $NEW" "api $OLD"
assert_eq "commit fails: later apps still run" "$(grep -c '\[api\] prd already pins' "$T/out")" 1
echo "stale title" > "$PRS/1/title"
run "web $MID"
assert_eq "stale title: corrected" "$(cat "$PRS/1/title")" "chore(web): promote prd image tag to 1.0.1"
assert_eq "stale title: commit unchanged" "$(head_of web)" "$head"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
