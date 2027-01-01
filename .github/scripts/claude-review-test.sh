#!/usr/bin/env bash
# claude-review.yml's `if:` and shell steps against fixtures, and the JSON its
# claude_args carries; run from the repo root.
set -euo pipefail

fail() {
    echo "claude-review test: $*" >&2
    exit 1
}

WORKFLOW_FILE=.github/workflows/claude-review.yml
step='.jobs.claude-review.steps[] | select(.id == "scope")'
script="$(yq -e -r "$step | .run" "$WORKFLOW_FILE")"
verdicts_jq="$(yq -e -r "$step | .env.VERDICTS" "$WORKFLOW_FILE")"
comment_jq="$(yq -e -r "$step | .env.COMMENT" "$WORKFLOW_FILE")"
recheck_jq="$(yq -e -r "$step | .env.RECHECK" "$WORKFLOW_FILE")"
base_changes_jq="$(yq -e -r "$step | .env.BASE_CHANGES" "$WORKFLOW_FILE")"
REVIEWER="$(yq -e -r '.jobs.claude-review.env.REVIEWER' "$WORKFLOW_FILE")"
export REVIEWER

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Whether the review runs for an event, given the permission the commenter job
# outputs when its own condition lets it start. Both conditions are evaluated as
# JavaScript, with GitHub's own rules where they differ: a missing property is
# an empty string
# (docs.github.com/en/actions/reference/workflows-and-actions/contexts), and a
# condition with no status function also needs `success()`. `==` ignores a
# string's case there, which no case here can show
# (docs.github.com/en/actions/reference/workflows-and-actions/expressions).
commenter_if="$(yq -e -r '.jobs.commenter.if' "$WORKFLOW_FILE")"
review_if="$(yq -e -r '.jobs.claude-review.if' "$WORKFLOW_FILE")"
[[ "$(yq -e -r '.jobs.claude-review.needs' "$WORKFLOW_FILE")" == commenter ]] ||
    fail "the review does not wait for the commenter job"
assert_gate() {
    local want="$1" name="$2" event_name="$3" event="$4" got
    got="$(COMMENTER_IF="$commenter_if" REVIEW_IF="$review_if" EVENT_NAME="$event_name" EVENT="$event" PERMISSION="${5:-}" node -e '
        const github = { repository: "org/repo", event_name: process.env.EVENT_NAME, event: JSON.parse(process.env.EVENT) };
        const cancelled = () => false;
        const holds = (condition) => eval(condition.replace(/\b[a-z_]+(\.[a-z_]+)+/g, (path) => "(" + path.replaceAll(".", "?.") + " ?? \"\")"));
        const started = holds(process.env.COMMENTER_IF);
        const needs = { commenter: { outputs: started ? { permission: process.env.PERMISSION } : {} } };
        const statusCheckPasses = /\b(always|cancelled|failure)\(\)/.test(process.env.REVIEW_IF) || started;
        console.log(statusCheckPasses && holds(process.env.REVIEW_IF) ? "run" : "skip");')" || fail "gate $name: a condition did not evaluate"
    [[ "$got" == "$want" ]] || fail "gate $name: the review would $got, want $want"
}
# pr_event <head repo> <author type> <draft>
pr_event() {
    jq -nc --arg repo "$1" --arg type "$2" --argjson draft "$3" \
        '{pull_request: {head: {repo: {full_name: $repo}}, user: {type: $type}, draft: $draft}}'
}
assert_gate run "own branch" pull_request "$(pr_event org/repo User false)"
assert_gate skip fork pull_request "$(pr_event fork/repo User false)"
assert_gate skip bot pull_request "$(pr_event org/repo Bot false)"
assert_gate skip draft pull_request "$(pr_event org/repo User true)"
# comment_event <body> [whether on a PR, whose issue alone has the pull_request
# key, default true]
comment_event() {
    jq -nc --arg body "$1" --argjson pr "${2:-true}" \
        '{comment: {body: $body}, issue: ({number: 7} + if $pr then {pull_request: {}} else {} end)}'
}
assert_gate run "an admin's command" issue_comment "$(comment_event /claude-review)" admin
assert_gate skip "a writer's command" issue_comment "$(comment_event /claude-review)" write
assert_gate skip "a command whose lookup failed" issue_comment "$(comment_event /claude-review)"
assert_gate skip "another comment" issue_comment "$(comment_event 'then /claude-review it')" admin
assert_gate skip "command on an issue" issue_comment "$(comment_event /claude-review false)" admin

# Serves $PAGES/<kind>.<n>.json in page order, each through --jq as gh does,
# and only page 1 without --paginate; anything else is a call no step may
# make.
gh() {
    local paginate=false path="" expr="" kind
    [[ "${1:-}" == api ]] || { echo "gh stub: unexpected: $*" >&2; return 1; }
    shift
    while (($#)); do
        case "$1" in
        --paginate) paginate=true ;;
        --jq) expr="$2"; shift ;;
        -*) echo "gh stub: unexpected flag $1" >&2; return 1 ;;
        *) path="$1" ;;
        esac
        shift
    done
    case "$path" in
    "repos/$GITHUB_REPOSITORY/pulls/$PR/reviews?per_page=100") kind=reviews ;;
    "repos/$GITHUB_REPOSITORY/pulls/$PR/comments?per_page=100") kind=comments ;;
    "repos/$GITHUB_REPOSITORY/issues/$PR/events?per_page=100") kind=events ;;
    "repos/$GITHUB_REPOSITORY/pulls/$PR") kind=pull ;;
    "repos/$GITHUB_REPOSITORY/collaborators/${COMMENTER:-}/permission") kind=permission ;;
    *) echo "gh stub: unexpected path $path" >&2; return 1 ;;
    esac
    local page=1
    while [[ -f "$PAGES/$kind.$page.json" ]]; do
        jq -rcS "$expr" "$PAGES/$kind.$page.json" || return
        $paginate || break
        page=$((page + 1))
    done
}
export -f gh

# A commit by number, or a real one as it is.
sha() { if [[ "$1" =~ ^[0-9a-f]{40}$ ]]; then echo "$1"; else printf '%040d' "$1"; fi; }
at() { printf '2026-01-01T00:%02d:00Z' "$1"; }
# review <author> <commit> <body> [minute submitted, default the commit's number]
review() {
    jq -nc --arg by "$1" --arg sha "$(sha "$2")" --arg body "$3" --arg at "$(at "${4:-$2}")" \
        '{user: {login: $by}, commit_id: $sha, body: $body, submitted_at: $at}'
}
# comment <id> <body> [id it replies to] [minute created, default the id]
comment() {
    jq -nc --arg by "$bot" --argjson id "$1" --arg body "$2" --argjson to "${3:-null}" --arg at "$(at "${4:-$1}")" \
        '{id: $id, in_reply_to_id: $to, created_at: $at, user: {login: $by}, path: "a.rs", line: null, original_line: 7, body: $body, diff_hunk: "@@"}'
}
# event <type> <minute created>, an issue event of the PR.
event() { jq -nc --arg ev "$1" --arg at "$(at "$2")" '{event: $ev, created_at: $at}'; }
page() { jq -sc . >"$PAGES/$1.$2.json"; }

# Runs the step for case $1 over the pages it wrote and the PR as it is live,
# an empty body served as null as the API does (rust-lang/rust#165855), its
# outputs in $work/$1.out, and returns the step's status.
scope_step() {
    : >"$work/$1.out"
    jq -nc --arg ref "$live_base" --arg title "$title" --arg body "$body" \
        '{base: {ref: $ref}, $title, body: (if $body == "" then null else $body end)}' >"$PAGES/pull.1.json"
    PAGES="$PAGES" GITHUB_REPOSITORY=org/repo PR=7 RUNNER_TEMP="$work/$1.tmp" GITHUB_OUTPUT="$work/$1.out" \
        VERDICTS="$verdicts_jq" COMMENT="$comment_jq" RECHECK="$recheck_jq" BASE_CHANGES="$base_changes_jq" BASE_REF=main \
        HEAD="$(sha 9)" CHANGES="$changes" bash --noprofile --norc -eo pipefail -c "$script"
}

# The same, failing the test unless it passes, and sets $dir, $comments,
# $recheck, $edited, $text_hash and $verdicts.
run_step() {
    local out="$work/$1.out"
    scope_step "$1" || fail "$1: the step failed"
    dir="$(sed -n 's/^dir=//p' "$out")"
    comments="$(sed -n 's/^comments=//p' "$out")"
    recheck="$(sed -n 's/^recheck=//p' "$out")"
    edited="$(sed -n 's/^edited=//p' "$out")"
    text_hash="$(sed -n 's/^text_hash=//p' "$out")"
    verdicts="$dir/verdicts.jsonl"
    [[ -f "$comments" ]] || fail "$1: no comments file at '$comments'"
    [[ -f "$recheck" ]] || fail "$1: no recheck file at '$recheck'"
    [[ -f "$verdicts" ]] || fail "$1: no verdicts file at '$verdicts'"
    [[ "$text_hash" =~ ^[0-9a-f]{12}$ ]] || fail "$1: no text hash, got '$text_hash'"
}

# The finding ids of the recheck file, each with its replies' ids.
assert_recheck() {
    local name="$1" want="$2" got
    run_step "$name"
    got="$(jq -c -s 'map([.finding.id, (.replies | map(.id))])' "$recheck")"
    [[ "$got" == "$want" ]] || fail "$name: recheck $got, want $want"
}

# A case's PR is live with this base, title and body, and it runs for an
# event that edits neither, unless it sets $changes as that event carries it.
new_case() {
    PAGES="$work/$1"
    mkdir -p "$PAGES"
    for kind in reviews comments events; do printf '' | page "$kind" 1; done
    live_base=main changes=null title='a title' body=$'a body\nof two lines'
}

# The verdicts the diff step replays, oldest first, as `<commit>/<C or I>/<ids>`:
# the commit's number, complete or incomplete, and the ids listed as judged.
assert_verdicts() {
    local name="$1" want="$2" got
    run_step "$name"
    got="$(jq -r -s 'map("\(.commit_id | tonumber)/\(if .incomplete then "I" else "C" end)/\(.read | join(","))") | join(" ")' "$verdicts")"
    [[ "$got" == "$want" ]] || fail "$name: verdicts '$got', want '$want'"
}

bot='github-actions[bot]'

new_case first
assert_verdicts first ""

# The MCP tool's one page was what hid pixtuoid#1648's newest reviews.
new_case newest-on-page-2
review "$bot" 1 'Blocking: 0' | page reviews 1
review "$bot" 2 $'Blocking: 1\n\n**Verdict:** one blocking finding' | page reviews 2
assert_verdicts newest-on-page-2 "1/C/ 2/C/"

# Only the bot's reviews whose first line is a verdict count; a list-less
# incomplete one is kept, since it can only keep units in scope.
new_case no-verdict
{
    review "$bot" 1 'Blocking: 0'
    review "$bot" 2 ''
    review "$bot" 3 $'**Verdict:** fine\nBlocking: 0'
    review "$bot" 4 $'Blocking: incomplete\n\n**Verdict:** read nothing'
    review someone 5 'Blocking: 0'
} | page reviews 1
assert_verdicts no-verdict "1/C/ 4/I/"

# Step 3's `Read:` list, as VERDICTS parses it: each unit line's id, a twin
# group's included, past blank lines; a sub-bullet, prose or an item line
# is no id, so the unit it stands for stays in scope.
new_case incomplete-listed
{
    review "$bot" 1 'Blocking: 0'
    review "$bot" 2 $'Blocking: incomplete\n\nRead:\n- 0123456789ab src/x.rs:+40,3\n \t\n- 0123456789ac.2 b.rs:+1,1,+9,1\n  - 0123456789ad a.rs:+12,1\n- a.rs: fn foo\nthen prose\n'
} | page reviews 1
assert_verdicts incomplete-listed "1/C/ 2/I/0123456789ab,0123456789ac.2"

# After a manual base change only a review whose run started later counts: not
# commit 40's, sent after the change at minute 20 by a run in flight at it. The
# older change at minute 2, alone on page 1, catches reading the oldest change or
# one page.
new_case base-changed
{
    review "$bot" 40 $'Blocking: 0\nStarted: '"$(at 19)"
    review "$bot" 55 $'Blocking: 0\nStarted: '"$(at 21)"
} | page reviews 1
event base_ref_changed 2 | page events 1
event base_ref_changed 20 | page events 2
assert_verdicts base-changed "55/C/"
# The recheck window counts a review that the replay drops: its run read the
# reply.
new_case recheck-base-changed
review "$bot" 1 $'Blocking: 0\nStarted: '"$(at 3)" 4 | page reviews 1
event base_ref_changed 5 | page events 1
{ comment 1 'finding'; comment 2 'fixed' 1; } | page comments 1
assert_recheck recheck-base-changed '[]'
# GitHub's own retarget drops no review.
new_case auto-retarget
{ review "$bot" 1 'Blocking: 0'; review "$bot" 3 'Blocking: 0'; } | page reviews 1
event automatic_base_change_succeeded 2 | page events 1
assert_verdicts auto-retarget "1/C/ 3/C/"

# A re-run keeps its event, so a re-run after a retarget of a run from before
# it reads the base the PR has left; it fails, never posting a verdict.
new_case stale-base
live_base=other
if scope_step stale-base >"$work/stale-base.log" 2>&1; then
    fail "stale-base: a run whose base the PR has left passed"
fi
grep -q '^::error::' "$work/stale-base.log" || fail "stale-base: the step crashed: $(cat "$work/stale-base.log")"

# The MCP tool stops at 100 comments, the oldest, so the newest round's
# findings were the ones a re-review could not see.
new_case comments
{ comment 1 $'**blocking**: first\nsecond line'; comment 2 'old'; } | page comments 1
comment 3 'newest' | page comments 2
run_step comments
[[ "$(wc -l <"$comments" | tr -d ' ')" == 3 ]] || fail "comments: want 3 lines, got: $(cat "$comments")"
jq -e -s '[.[].body] == ["**blocking**: first\nsecond line", "old", "newest"]
    and .[0].line == 7 and .[0].path == "a.rs"
    and (.[0] | has("diff_hunk") | not)' "$comments" >/dev/null ||
    fail "comments: wrong lines: $(cat "$comments")"

# Until a complete review, any reply may be one no review has checked. Another
# reviewer's finding is rechecked as this review's own is.
new_case recheck-first
{
    comment 2 'finding'
    comment 3 'FIXED in x' 2
    comment 4 'a nit' | jq -c '.user.login = "coderabbitai[bot]"'
} | page comments 1
assert_recheck recheck-first '[[2,[3]],[4,[]]]'

# The last complete review's run started at minute 22, so a reply at 25, while
# it ran, is still unchecked, and one at 21 was checked. The complete one before
# it names no start, so reading that one would recheck every reply. The
# incomplete one after it started at minute 26 and may have checked none.
# Comment 10, which nobody answered, is rechecked however old, or resolving its
# thread in silence would pass. A new reply brings the old ones, since it may
# correct one of them.
new_case recheck-window
{
    review "$bot" 2 'Blocking: 0' 20
    review "$bot" 3 "Blocking: 0"$'\n'"Started: $(at 22)" 30
    review "$bot" 4 $'Blocking: incomplete\nStarted: '"$(at 26)" 41
} | page reviews 1
{
    comment 1 'a'
    comment 2 'FIXED' 1 21
    comment 3 'b'
    comment 4 'FIXED' 3 25
    comment 7 'd'
    comment 8 'FIXED' 7 12
    comment 9 'still broken?' 7 40
    comment 10 'e'
} | page comments 1
assert_recheck recheck-window '[[3,[4]],[7,[8,9]],[10,[]]]'

# The lines of the title and body the step lists for the scope, or "none" when
# it names no file and the whole title and body stay in scope.
assert_edited() {
    local name="$1" want="$2" got=none
    run_step "$name"
    if [[ -n "$edited" ]]; then
        [[ -f "$edited" ]] || fail "$name: no edited file at '$edited'"
        got="$(cat "$edited")"
    fi
    [[ "$got" == "$want" ]] || fail "$name: edited '$got', want '$want'"
}

# judged <commit> [first line]: the bot's summary at <commit> of the
# case's title and body as they are now, with the `Text:` line step 3 asks for,
# its hash the scope step's own.
judged() {
    run_step "$(basename "$PAGES")-judged"
    review "$bot" "$1" "$(printf '%s\nText: %s\n\n**Verdict:** fine' "${2:-Blocking: 0}" "$text_hash")"
}
# edit <title or body> <text>: the case's event edits that field to <text>.
edit() {
    local from
    if [[ "$1" == title ]]; then from="$title" title="$2"; else from="$body" body="$2"; fi
    changes="$(jq -c --arg f "$1" --arg from "$from" '(. // {}) + {($f): {from: $from}}' <<<"$changes")"
}

# After a complete review of the text at the head, an edit lists only the lines
# it removed or added, so a deletion alone still leaves one in scope, and a
# quoted line keeps its own "> ".
new_case edit-body
body=$'keep\nold\nmid\ngone\n> quote\nkeep too'
judged 9 | page reviews 1
edit body $'keep\nnew\nmid\n> quote\nkeep too\n> added'
assert_edited edit-body $'body: < old\nbody: > new\nbody: < gone\nbody: > > added'
new_case edit-title
judged 9 | page reviews 1
edit title 'new title'
assert_edited edit-title $'title: < a title\ntitle: > new title'
# An empty body has no line, so clearing one lists only what it removed, and
# filling one after a review of none lists only what it added.
new_case edit-clear
judged 9 | page reviews 1
edit body ''
assert_edited edit-clear $'body: < a body\nbody: < of two lines'
new_case edit-fill
body=''
judged 9 | page reviews 1
edit body 'a first body'
assert_edited edit-fill 'body: > a first body'

# Any other event, a base-only edit included, keeps the whole title and body,
# since a push or a new base can leave an old sentence untrue.
new_case edit-none
judged 9 | page reviews 1
assert_edited edit-none none
new_case edit-base
judged 9 | page reviews 1
changes="$(jq -nc --arg sha "$(sha 1)" '{base: {ref: {from: "dev"}, sha: {from: $sha}}}')"
assert_edited edit-base none

# So does an edit unless the newest verdict of the current base is a complete
# one at its head naming the text the edit started from: one at an older head
# means the edit cancelled a push's run, an incomplete one may have left lines
# unread, one from before a base change judged them against the old base, one
# naming other text missed an edit whose run, its own or a draft's
# ready_for_review one, ended without a verdict, and one without the line, or
# with it garbled, names no text.
new_case edit-after-push
judged 8 | page reviews 1
edit title 'new title'
assert_edited edit-after-push none
new_case edit-after-incomplete
{ judged 9; judged 9 'Blocking: incomplete'; } | page reviews 1
edit title 'new title'
assert_edited edit-after-incomplete none
new_case edit-after-base-change
judged 9 | page reviews 1
event base_ref_changed 10 | page events 1
edit title 'new title'
assert_edited edit-after-base-change none
new_case edit-after-lost-run
judged 9 | page reviews 1
body='an edit no verdict judged'
edit body 'the next edit'
assert_edited edit-after-lost-run none
new_case edit-without-text
review "$bot" 9 'Blocking: 0' | page reviews 1
edit title 'new title'
assert_edited edit-without-text none

# A re-run replays its event's changes while the text has moved on, so the
# lines are the live text's against the judged one, a later edit's included,
# and a later edit of the field the event left alone names other text.
new_case edit-rerun
judged 9 | page reviews 1
edit body 'the edit re-run'
body='a later edit'
assert_edited edit-rerun $'body: < a body\nbody: < of two lines\nbody: > a later edit'
new_case edit-rerun-other-field
judged 9 | page reviews 1
edit body 'the edit re-run'
title='a later title'
assert_edited edit-rerun-other-field none

# The PR a run judges: its event's as the event carries it, since a re-run's
# check is on that head, or the live one when a comment names only the number.
pr_script="$(yq -e -r '.jobs.claude-review.steps[] | select(.id == "pr") | .run' "$WORKFLOW_FILE")"
assert_pr() {
    local name="$1" event="$2" want="$3" got
    : >"$work/$name.out"
    echo "$event" >"$work/$name.event"
    PAGES="$PAGES" GITHUB_REPOSITORY=org/repo PR=7 GITHUB_EVENT_PATH="$work/$name.event" GITHUB_OUTPUT="$work/$name.out" \
        bash --noprofile --norc -eo pipefail -c "$pr_script" || fail "$name: the step failed"
    got="$(tr '\n' ' ' <"$work/$name.out")"
    [[ "$got" == "$want" ]] || fail "$name: outputs '$got', want '$want'"
}
pull() { jq -nc --arg b "$1" --arg h "$2" '{number: 7, base: {ref: "main", sha: $b}, head: {sha: $h}}'; }
new_case pr-event
pull live-base live-head >"$PAGES/pull.1.json"
assert_pr pr-event "$(jq -nc --argjson pr "$(pull base head)" '{pull_request: $pr}')" 'number=7 base_ref=main base_sha=base head=head '
new_case pr-comment
pull live-base live-head >"$PAGES/pull.1.json"
assert_pr pr-comment "$(comment_event /claude-review)" 'number=7 base_ref=main base_sha=live-base head=live-head '

# The commenter job's output, which the review's condition above reads.
# shellcheck disable=SC2016 # a workflow expression, compared as text
[[ "$(yq -e -r '.jobs.commenter.outputs.permission' "$WORKFLOW_FILE")" == '${{ steps.permission.outputs.permission }}' ]] ||
    fail "the commenter job does not output its step's permission"
commenter_script="$(yq -e -r '.jobs.commenter.steps[] | select(.id == "permission") | .run' "$WORKFLOW_FILE")"
new_case commenter
echo '{"permission": "write"}' >"$PAGES/permission.1.json"
: >"$work/commenter.out"
PAGES="$PAGES" GITHUB_REPOSITORY=org/repo PR=7 COMMENTER=someone GITHUB_OUTPUT="$work/commenter.out" \
    bash --noprofile --norc -e -c "$commenter_script" || fail "the commenter step failed"
[[ "$(<"$work/commenter.out")" == permission=write ]] || fail "the commenter step wrote '$(<"$work/commenter.out")'"

# The diff step, over a real repo: base b, the PR's commits p1 and p2, then a
# merge of the base's next commit b2, resolving their conflict in a; the base
# then moves on to b3, and the checkout past the event's head to p3. p2 also
# marks the PR's files -diff and generated, which must not hide their hunks.
diff_script="$(yq -e -r '.jobs.claude-review.steps[] | select(.id == "diff") | .run' "$WORKFLOW_FILE")"
units_py="$(yq -e -r '.jobs.claude-review.steps[] | select(.id == "diff") | .env.UNITS' "$WORKFLOW_FILE")"
g() { git -C "$repo" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
repo="$work/repo"
git init -q -b main "$repo"
echo base >"$repo/a" && g add a && g commit -qm b
g switch -qc pr
echo one >"$repo/p1" && g add p1 && g commit -qm p1 && p1="$(g rev-parse HEAD)"
echo two >"$repo/p2" && echo pr >"$repo/a" && echo 'p* -diff linguist-generated' >"$repo/.gitattributes" &&
    g add p2 a .gitattributes && g commit -qm p2
g switch -q main && echo b2 >"$repo/b2" && echo main >"$repo/a" && g add b2 a && g commit -qm b2
g update-ref refs/remotes/origin/main main
g switch -q pr && { g merge -q main >/dev/null || true; } && echo both >"$repo/a" && g add a &&
    g commit -q --no-edit && merge="$(g rev-parse HEAD)"
g switch -q main && echo b3 >"$repo/b3" && g add b3 && g commit -qm b3
g update-ref refs/remotes/origin/main main && g switch -q pr
# The PR moves on to p3 after the event the step runs for.
echo three >"$repo/p3" && g add p3 && g commit -qm p3

# A verdict as VERDICTS writes it: verdict <commit> <incomplete> [judged id…].
verdict() {
    local c="$1" inc="$2"
    shift 2
    jq -nc --arg c "$c" --argjson inc "$inc" '{commit_id: $c, incomplete: $inc, read: $ARGS.positional}' --args "$@"
}
# Runs the step as run $1 at head $2 in $repo, over the verdicts on stdin;
# units_of and whole_of read its outputs.
run_diff() {
    local dir="$work/diff-$1"
    mkdir -p "$dir"
    cat >"$dir/verdicts.jsonl"
    run_diff_in "$1" "$2" "$dir"
}
# The same over directory $3, whose verdicts.jsonl it reads: run_diff's own,
# or the scope step's.
run_diff_in() {
    : >"$work/diff-$1.out"
    (cd "$repo" && BASE_REF=main HEAD="$2" DIR="$3" UNITS="$units_py" GITHUB_OUTPUT="$work/diff-$1.out" \
        bash --noprofile --norc -eo pipefail -c "$diff_script") || fail "diff $1: the step failed"
}
units_of() { sed -n 's/^units=//p' "$work/diff-$1.out"; }
whole_of() { sed -n 's/^whole=//p' "$work/diff-$1.out"; }
# The paths the scope of run $1 names, sorted.
paths() { sed -nE 's/^- [^ ]+ (.*):[^:]*$/\1/p' "$(units_of "$1")" | sort | tr '\n' ' '; }
# The ids of the units in file $2 in the scope of run $1, one per line.
ids_of() { awk -v p="$2" 'substr($0, index($0, $3)) ~ "^" p ":" { print $2 }' "$(units_of "$1")"; }

run_diff whole "$merge" </dev/null
[[ "$(paths whole)" == ".gitattributes a p1 p2 " ]] || fail "diff whole: with no verdict every unit is in scope, got: $(paths whole)"
grep -q ' p1:+1,1$' "$(units_of whole)" || fail "diff whole: the PR's own .gitattributes turned p1's hunk into a file unit"
grep -qx '+one' "$(whole_of whole)" || fail "diff whole: the PR's own .gitattributes hid p1's hunk"
p1_id="$(ids_of whole p1)"

# A unit the merge of main left alone keeps its id, so a complete review of p1
# judged it.
verdict "$p1" false | run_diff complete "$merge"
[[ "$(paths complete)" == ".gitattributes a p2 " ]] || fail "diff complete: want the units new since p1, got: $(paths complete)"
grep -qx '+one' "$(whole_of complete)" || fail "diff complete: the whole diff lacks p1's hunk"

# An incomplete review takes out only what it lists as judged: a unit it left
# off, or an id it was never given, keeps p1 in scope.
verdict "$p1" true | run_diff left-off "$merge"
[[ "$(paths left-off)" == ".gitattributes a p1 p2 " ]] || fail "diff left-off: want p1 kept, got: $(paths left-off)"
verdict "$p1" true 0123456789ab | run_diff invented "$merge"
[[ "$(paths invented)" == ".gitattributes a p1 p2 " ]] || fail "diff invented: want p1 kept, got: $(paths invented)"
verdict "$p1" true "$p1_id" | run_diff listed "$merge"
[[ "$(paths listed)" == ".gitattributes a p2 " ]] || fail "diff listed: want p1 judged, got: $(paths listed)"

# Reruns at one head shrink the scope by what each lists, and a verdict on a
# commit a force-push dropped is skipped.
a_id="$(ids_of whole a)" p2_id="$(ids_of whole p2)"
{
    verdict "$merge" true "$a_id" "$p1_id"
    verdict 0000000000000000000000000000000000000009 true "$p2_id"
    verdict "$merge" true "$p2_id"
} | run_diff reruns "$merge"
[[ "$(paths reruns)" == ".gitattributes " ]] || fail "diff reruns: want only .gitattributes left, got: $(paths reruns)"

# An edit of the title or body re-runs the review at the same head, and after
# a complete review there no unit is left, so it reads only the edit's lines.
verdict "$merge" false | run_diff edited "$merge"
[[ -z "$(paths edited)" ]] || fail "diff edited: a complete review at the head left units in scope: $(paths edited)"

# The format step 3 asks for, a line the step wrote, parses back to its id.
new_case read-back
review "$bot" 1 "$(printf 'Blocking: incomplete\n\nRead:\n%s' "$(grep ' p1:' "$(units_of whole)")")" | page reviews 1
assert_verdicts read-back "1/I/$p1_id"

# The scope step's files, read by the diff step as they are: an incomplete
# review of p1 that judged p1's unit takes it out, and one that listed
# nothing keeps it.
new_case handoff
review "$bot" "$p1" "$(printf 'Blocking: incomplete\n\nRead:\n%s' "$(grep ' p1:' "$(units_of whole)")")" 1 | page reviews 1
run_step handoff
run_diff_in handoff "$merge" "$dir"
[[ "$(paths handoff)" == ".gitattributes a p2 " ]] || fail "diff handoff: want p1 judged through the scope step's files, got: $(paths handoff)"
new_case handoff-incomplete
review "$bot" "$p1" 'Blocking: incomplete' 1 | page reviews 1
run_step handoff-incomplete
[[ "$(jq -r '"\(.commit_id) \(.incomplete)"' "$verdicts")" == "$p1 true" ]] ||
    fail "handoff-incomplete: want the list-less incomplete verdict kept, got: $(cat "$verdicts")"
run_diff_in handoff-incomplete "$merge" "$dir"
[[ "$(paths handoff-incomplete)" == ".gitattributes a p1 p2 " ]] || fail "diff handoff-incomplete: an incomplete review that listed nothing took p1 out"

# A push that shifts a hunk's lines keeps its id when its context holds, and an
# edit next to a hunk changes it; twins are one unit whose id counts them, so
# one more twin re-reads the group; a mode change keys the file's first hunk;
# a path with " b/" in it keeps its name.
repo="$work/shift"
git init -q -b main "$repo"
seq 1 40 | sed 's/^/l/' >"$repo/s"
# Three identical blocks with identical blank lines around them, so their
# hunks match context and all.
for _ in 1 2 3; do printf '\n\n\n\nfn a() {\n    x\n}\n\n\n\n\n'; done >"$repo/w"
# The same change in two different items is two units, not twins.
printf 'fn a() {\n    x\n}\n\n\n\n\n\n\n\nfn b() {\n    x\n}\n' >"$repo/v"
mkdir -p "$repo/d b" && echo old >"$repo/d b/c" && echo old >"$repo/x.sh"
g add s w v "d b/c" x.sh && g commit -qm b && g update-ref refs/remotes/origin/main main
g switch -qc pr
sed -i.bak -e 's/^l10$/x10/' -e 's/^l30$/x30/' "$repo/s" && rm "$repo/s.bak"
awk '/^    x$/ && n < 2 { n++; print "    y"; next } { print }' "$repo/w" >"$repo/w.new" && mv "$repo/w.new" "$repo/w"
sed -i.bak 's/^    x$/    y/' "$repo/v" && rm "$repo/v.bak"
echo new >"$repo/d b/c" && echo new >"$repo/x.sh"
g add s w v "d b/c" x.sh && g commit -qm one && one="$(g rev-parse HEAD)"
run_diff one "$one" </dev/null
[[ "$(grep -c ' w:' "$(units_of one)")" == 1 ]] || fail "diff one: twins split into units"
[[ "$(ids_of one w)" == *.2 ]] || fail "diff one: want the two twins as one unit counting them, got '$(ids_of one w)'"
[[ "$(ids_of one v | wc -l | tr -d ' ')" == 2 && "$(ids_of one v)" != *.* ]] ||
    fail "diff one: the same change in two items must be two units, got '$(ids_of one v)'"
grep -q ' d b/c:+1,1$' "$(units_of one)" || fail "diff one: a path with \" b/\" lost its name"
x30="$(ids_of one s | tail -n 1)"
{ printf 't1\nt2\nt3\n'; cat "$repo/s"; } >"$repo/s.new" && mv "$repo/s.new" "$repo/s"
awk '/^    x$/ { print "    y"; next } { print }' "$repo/w" >"$repo/w.new" && mv "$repo/w.new" "$repo/w"
chmod +x "$repo/x.sh"
g add s w x.sh && g commit -qm two && two="$(g rev-parse HEAD)"
verdict "$one" false | run_diff two "$two"
grep -q " $x30 " "$(units_of two)" && fail "diff two: a shifted hunk whose context held came back"
grep -q ' s:+1,' "$(units_of two)" || fail "diff two: the new hunk at the top of s is not in scope"
[[ "$(ids_of two w)" == *.3 ]] || fail "diff two: one more twin must re-read the group, got '$(ids_of two w)'"
grep -q ' x.sh:' "$(units_of two)" || fail "diff two: a mode change left the file's unit out of scope"
grep -q ' v:' "$(units_of two)" && fail "diff two: an untouched file came back"

# A file the base marks generated is no unit and stays in the whole diff; one
# whose mark it negates is a unit like any other, and so is one renamed out from
# under a mark, under its new name. A complete review judged none of the marked
# ones, so they come into scope once the PR merges a base that no longer marks
# them.
# rec/new is nearer to like-new than to rec/gone, so the whole diff has rec/gone
# deleted where the marked files alone would pair the two as a rename.
repo="$work/generated"
git init -q -b main "$repo"
mkdir "$repo/rec"
printf '%s\n' 'rec/** linguist-generated' 'rec/by-hand -linguist-generated' \
    'lock linguist-generated=true' 'off linguist-generated=false' >"$repo/.gitattributes"
seq 30 >"$repo/rec/old"
seq 100 130 | sed 's/^115$/x/' >"$repo/like-new"
seq 100 130 | sed 's/^11.$/x/' >"$repo/rec/gone"
g add .gitattributes like-new rec && g commit -qm b && g update-ref refs/remotes/origin/main main
g switch -qc pr
g mv rec/old moved && sed -i.bak 's/^15$/fifteen/' "$repo/moved" && rm "$repo/moved.bak" && g add moved
for f in "rec/a b" rec/by-hand lock off src; do echo "$f" >"$repo/$f"; done
g rm -q like-new rec/gone && seq 100 130 >"$repo/rec/new"
g add rec lock off src && g commit -qm one && one="$(g rev-parse HEAD)"
run_diff generated "$one" </dev/null
[[ "$(paths generated)" == "moved off rec/by-hand src " ]] ||
    fail "diff generated: want a unit of each changed path the base does not mark generated, and no other, got: $(paths generated)"
grep -q ' moved:+12,7$' "$(units_of generated)" || fail "diff generated: a renamed file's unit is no hunk of the whole diff"
grep -qx '+rec/a b' "$(whole_of generated)" || fail "diff generated: the whole diff lacks a generated file's hunk"
g switch -q main && g rm -q .gitattributes && g commit -qm unmark && g update-ref refs/remotes/origin/main main
g switch -q pr && g merge -q --no-edit main
verdict "$one" false | run_diff unmarked "$(g rev-parse HEAD)"
[[ "$(paths unmarked)" == "lock rec/a b rec/gone rec/new " ]] ||
    fail "diff unmarked: want the files the base unmarked since a complete review, got: $(paths unmarked)"

# The scope comes in parts, one for each upkeep-reviewer: units join a part until
# the next would take it past the limit.
repo="$work/parts"
git init -q -b main "$repo"
seq 40 >"$repo/b" && g add b && g commit -qm b && g update-ref refs/remotes/origin/main main
g switch -qc pr
seq 100000 104000 >"$repo/a"
{ seq 100000 101200 && seq 20 && seq 100000 101200 && seq 21 40 && seq 100000 101200; } >"$repo/b"
g add a b && g commit -qm one
run_diff parts "$(g rev-parse HEAD)" </dev/null
[[ "$(sed -E 's/^- [^ ]+ (.*):.*/\1/' "$(units_of parts)" | tr '\n' ' ')" == "Part 1 a b Part 2 b b " ]] ||
    fail "diff parts: want a and b's first hunk, then b's other two, got: $(cat "$(units_of parts)")"

# claude-code-action splits claude_args like a shell before the CLI reads
# --settings and --agents as JSON, and review.yml runs this workflow from main,
# so an apostrophe ending a quote early (.github#28) breaks every repo's review
# once it lands. shlex stands in for the action's shell-quote, without parity
# on what our args don't use, such as $ expansion or # comments.
action='.jobs.claude-review.steps[] | select(.uses // "" | test("^anthropics/claude-code-action@"))'
claude_args="$(yq -e -r "$action | .with.claude_args" "$WORKFLOW_FILE")"
prompt="$(yq -e -r "$action | .with.prompt" "$WORKFLOW_FILE")"
contract_step='.jobs.claude-review.steps[] | select(.id == "contract")'
CLAUDE_ARGS="$claude_args" PROMPT="$prompt" CONTRACT="$(yq -e -r "$contract_step | .env.CONTRACT" "$WORKFLOW_FILE")" python3 -I -c '
import json, os, re, shlex
args = shlex.split(os.environ["CLAUDE_ARGS"])
json.loads(args[args.index("--settings") + 1])
agents = json.loads(args[args.index("--agents") + 1])
spawns = re.findall(r"[Ss]pawn (.*?)(?: for each| per |, given|\.)", os.environ["PROMPT"])
named = {name for spawn in spawns for name in re.findall(r"(?:the|one|an?) ([a-z-]+)", spawn)}
assert named == set(agents), f"the prompt spawns {named}, --agents holds {set(agents)}"
for agent in agents:
    assert isinstance(agents[agent]["tools"], list), f"--agents gives {agent} no tools"
# The contract deals its lenses out by name, and no spawn says which agent it is.
for agent in set(re.findall(r"[a-z]+-reviewer", os.environ["CONTRACT"])):
    assert agents[agent]["prompt"].startswith(f"You are the {agent}."), f"{agent} is not told its name"
' || fail "claude_args: --settings and --agents must split into JSON, the agents there the ones the prompt spawns, each given its tools and, where the contract names it, its name"

# The agents and the orchestrator get the contract from one file, which a step
# writes: a flag or a prompt that names no written file reviews without one.
mkdir "$work/contract"
DIR="$work/contract" CONTRACT=$'a `b` $c\n- %s' GITHUB_OUTPUT="$work/contract.out" \
    bash --noprofile --norc -eo pipefail -c "$(yq -e -r "$contract_step | .run" "$WORKFLOW_FILE")" ||
    fail "contract: the step failed"
[[ "$(cat "$(sed -n 's/^file=//p' "$work/contract.out")")" == $'a `b` $c\n- %s' ]] ||
    fail "contract: the file it names does not hold CONTRACT as it is"
# shellcheck disable=SC2016 # the expression is the workflow's own
[[ "$claude_args" == *'--append-subagent-system-prompt-file ${{ steps.contract.outputs.file }}'* && "$prompt" == *'read ${{ steps.contract.outputs.file }}'* ]] ||
    fail "contract: the subagents or the orchestrator are not given the file"

# Step 3's `Read:`, `Text:` and `Started:` lines are what the model writes;
# read-back, judged and base-changed hold VERDICTS to their format, and these
# hold the prompt to it, so a reworded prompt can't leave every unit, or the
# whole title and body, in scope forever.
# shellcheck disable=SC2016 # the backticks are the prompt's own, not expansions
[[ "$prompt" == *'an incomplete one ends with a `Read:` line, then the `- <id> <path>:<range>` line of each scope unit'* ]] ||
    fail "prompt: step 3 no longer asks for the \`Read:\` format VERDICTS parses"
# A unit listed as read leaves the next run's scope, unjudged if a stage is lost.
# shellcheck disable=SC2016 # the backticks are the prompt's own, not expansions
[[ "$prompt" == *'whose `Part` has a complete upkeep review and a complete skeptic'*'whose candidates each have a verifier'*'if kept and not a recheck with no reply, a comment from step 2'* ]] ||
    fail "prompt: step 3 lists a unit whose upkeep review, skeptic, verifier or posted finding is missing"
# shellcheck disable=SC2016 # the backticks and the expression are the prompt's own
[[ "$prompt" == *'its second line is exactly `Text: ${{ steps.scope.outputs.text_hash }}`'* ]] ||
    fail "prompt: step 3 no longer asks for the \`Text:\` line VERDICTS parses"
# shellcheck disable=SC2016 # the backticks and the expression are the prompt's own
[[ "$prompt" == *'its third exactly `Started: ${{ steps.start.outputs.at }}`'* ]] ||
    fail "prompt: step 3 no longer asks for the \`Started:\` line VERDICTS parses"
[[ "$(yq -r "$action | .with.classify_inline_comments" "$WORKFLOW_FILE")" == false ]] ||
    fail "classify_inline_comments: buffering would post inline reviews after the summary VERDICT needs as the newest"

# The step that sets the required check, run over a case's reviews at head 9
# for a job started at $3, minute 0 unless given.
# A crash fails the check too, so a fail counts only with the step's ::error::.
check_step='.jobs.claude-review.steps[] | select(.env.VERDICT != null)'
check_script="$(yq -e -r "$check_step | .run" "$WORKFLOW_FILE")"
check_jq="$(yq -e -r "$check_step | .env.VERDICT" "$WORKFLOW_FILE")"
assert_check() {
    local name="$1" want="$2" got=pass
    PAGES="$PAGES" GITHUB_REPOSITORY=org/repo PR=7 HEAD_SHA="$(sha 9)" STARTED="${3-$(at 0)}" VERDICT="$check_jq" \
        bash --noprofile --norc -eo pipefail -c "$check_script" >"$work/$name.out" 2>"$work/$name.err" || got=fail
    [[ "$got" == pass ]] || grep -q '^::error::' "$work/$name.out" || fail "check $name: the step crashed: $(cat "$work/$name.err")"
    [[ "$got" == "$want" ]] || fail "check $name: the check would $got, want $want"
}
clean=$'Blocking: 0\n\n**Verdict:** no findings'

new_case check-clean
review "$bot" 9 "$clean" | page reviews 1
assert_check check-clean pass

new_case check-none
assert_check check-none fail

new_case check-blocking
review "$bot" 9 'Blocking: 1' | page reviews 1
assert_check check-blocking fail

new_case check-incomplete
review "$bot" 9 'Blocking: incomplete' | page reviews 1
assert_check check-incomplete fail

# An inline comment is a review with an empty body, so alone it is no verdict,
# and after a summary it is a finding of a run that stopped before its own.
new_case check-inline-only
review "$bot" 9 '' | page reviews 1
assert_check check-inline-only fail
new_case check-inline-after
{ review "$bot" 9 "$clean"; review "$bot" 9 '' 10; } | page reviews 1
assert_check check-inline-after fail

new_case check-other-user
review someone 9 "$clean" | page reviews 1
assert_check check-other-user fail

# A head whose own review ended without its summary must not pass on the
# previous head's.
new_case check-older-head
review "$bot" 8 "$clean" | page reviews 1
assert_check check-older-head fail

# A re-review at the head decides, its page past the first included.
new_case check-rereview-clean
review "$bot" 9 'Blocking: 1' | page reviews 1
review "$bot" 9 "$clean" 10 | page reviews 2
assert_check check-rereview-clean pass
new_case check-rereview-blocks
{ review "$bot" 9 "$clean"; review "$bot" 9 'Blocking: 1' 10; } | page reviews 1
assert_check check-rereview-blocks fail

# A re-run at the same head finds the earlier run's review there. The case
# runs the real start step, so a renamed output or a format `fromdate` rejects
# fails here instead of in every repo's review.
started_from="$(yq -e -r "$check_step | .env.STARTED" "$WORKFLOW_FILE")"
[[ "$started_from" =~ ^\$\{\{\ steps\.([A-Za-z0-9_-]+)\.outputs\.([A-Za-z0-9_-]+)\ \}\}$ ]] ||
    fail "STARTED: '$started_from' names no step's output"
start_key="${BASH_REMATCH[2]}"
start_script="$(yq -e -r ".jobs.claude-review.steps[] | select(.id == \"${BASH_REMATCH[1]}\") | .run" "$WORKFLOW_FILE")"
GITHUB_OUTPUT="$work/start.out" bash --noprofile --norc -eo pipefail -c "$start_script" || fail "start: the step failed"
new_case check-rerun-silent
review "$bot" 9 "$clean" | page reviews 1
assert_check check-rerun-silent fail "$(sed -n "s/^$start_key=//p" "$work/start.out")"
