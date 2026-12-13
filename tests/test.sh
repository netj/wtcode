#!/usr/bin/env bash
# tests for wtcode.sh
# usage: ./tests/test.sh                # run all
#        ./tests/test.sh test_name ...  # run specific tests
set -uo pipefail

WTCODE=$(cd "$(dirname "$0")/.." && pwd)/wtcode.sh
export WTCODE   # (the fake fzf stub calls back into it)
unset WTCODE_DEBUG WTCODE_CMD WTCODE_TOOL GIT_WORKTREE_ROOT 2>/dev/null || true
# tests must never send-keys into whatever pane/tab/window happens to be
# "current" -- force the exec-directly path regardless of the environment
# tests run in. Unsetting TMUX alone is NOT enough: --terminal-send-keys
# (the outside-tmux path, for Terminal.app/Ghostty/etc.) keys off
# TERM_PROGRAM/TERMINAL_EMULATOR instead, which survive even with TMUX
# unset since they describe the real GUI terminal hosting this shell (e.g.
# the Ghostty window running your actual tmux session). Forgetting this once
# sent real AppleScript/System-Events keystrokes into a live vim pane in an
# unrelated tmux session.
unset TMUX TMUX_PANE TERM_PROGRAM TERMINAL_EMULATOR 2>/dev/null || true
export WTCODE_TERMINAL_MODE=exec WTCODE_TMUX_MODE=exec
unset WTCODE_DETACHED 2>/dev/null || true
# (--detached only scripts Terminal.app with TERM_PROGRAM set, unset above; its
# tests set it along with a fake osascript)
# point the default tmux server at a throwaway socket dir, so nothing here can
# reach the real one. tests that need tmux start their own server there (see
# --private-tmux) and kill it after
TMUX_TMPDIR=$(mktemp -d); export TMUX_TMPDIR
trap 'tmux kill-server 2>/dev/null; rm -rf "$TMUX_TMPDIR"' EXIT
# the picker remembers its last state on disk; tests must not touch the real
# one (individual tests opt in by pointing this at a temp file)
export WTCODE_STATE_FILE=
unset WTCODE_BASE_REF WTCODE_BRANCH_SCOPE WTCODE_BRANCH_ORDER WTCODE_SPLIT 2>/dev/null || true

pass=0; fail=0; failures=()

red()   { printf '\033[31m%s\033[0m' "$*"; }
green() { printf '\033[32m%s\033[0m' "$*"; }
dim()   { printf '\033[2m%s\033[0m' "$*"; }

assert_eq() {
  local expected=$1 actual=$2 msg=${3:-}
  if [[ $expected == "$actual" ]]; then return 0; fi
  echo "  $(red FAIL): $msg" >&2
  echo "    expected: $expected" >&2
  echo "    actual:   $actual" >&2
  return 1
}

assert_contains() {
  local haystack=$1 needle=$2 msg=${3:-}
  if [[ $haystack == *"$needle"* ]]; then return 0; fi
  echo "  $(red FAIL): $msg" >&2
  echo "    expected substring: $needle" >&2
  echo "    actual:             $haystack" >&2
  return 1
}

--fake-claude-bin() {
  local bin; bin=$(mktemp -d)
  printf '#!/usr/bin/env bash\npwd\n' >"$bin/claude"
  chmod +x "$bin/claude"
  echo "$bin"
}

run_test() {
  local name=$1 dir orig_home=$HOME
  dir=$(mktemp -d)
  dir=$(cd "$dir" && pwd -P)   # canonicalize (macOS /tmp -> /private/tmp)
  cd "$dir"
  git init -q
  git checkout -q -b main 2>/dev/null || true
  git config user.email test@example.com
  git config user.name Test
  git config core.excludesfile /dev/null   # isolate from the dev machine's global gitignore
  git commit -q --allow-empty -m initial
  export GIT_WORKTREE_ROOT="$dir/wt"
  mkdir -p "$GIT_WORKTREE_ROOT"
  # --provision-claude-settings writes to ~/.claude.json -- redirect HOME so
  # tests never read or mutate the real developer's global Claude Code config
  export HOME="$dir"

  printf '%s ' "$name"
  if ( "$name" "$dir" ); then
    echo "$(green PASS)"
    pass=$((pass+1))
  else
    echo "$(red FAIL)"
    fail=$((fail+1))
    failures+=("$name")
  fi

  # cleanup
  if [[ -d $dir/.git ]]; then
    git -C "$dir" worktree list --porcelain 2>/dev/null | awk '/^worktree /{print $2}' |
      while read -r wt; do
        [[ $wt == "$dir" ]] || git -C "$dir" worktree remove --force "$wt" 2>/dev/null || true
      done
  fi
  cd /
  rm -rf "$dir"
  unset GIT_WORKTREE_ROOT
  export HOME=$orig_home
}

###############################################################################
# tests for branch -> worktree pre-check (commit 1f40287)
###############################################################################

test_branch_on_different_named_worktree() {
  local dir=$1
  git worktree add -q "$GIT_WORKTREE_ROOT/bar" -b foo
  local out
  out=$("$WTCODE" foo pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/bar" "$out" "wtcode foo should cd to bar/ where foo is checked out"
}

test_chaotic_case_branch_wins_over_dir() {
  local dir=$1
  # branch foo on bar/, AND dir foo/ exists holding another branch
  git worktree add -q "$GIT_WORKTREE_ROOT/bar" -b foo
  git worktree add -q "$GIT_WORKTREE_ROOT/foo" -b unrelated
  local out
  out=$("$WTCODE" foo pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/bar" "$out" "branch lookup must win over directory lookup"
}

test_matching_branch_and_dir_still_works() {
  local dir=$1
  git worktree add -q "$GIT_WORKTREE_ROOT/foo" -b foo
  local out
  out=$("$WTCODE" foo pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/foo" "$out" "matching branch+dir should still resolve"
}

test_branch_name_prefix_is_not_a_match() {
  local dir=$1 out
  # "feature" is only a path prefix of these; it is not a branch itself
  git worktree add -q "$GIT_WORKTREE_ROOT/b" -b feature/b
  out=$("$WTCODE" feature pwd 2>&1) && { echo "  expected failure, got: $out" >&2; return 1; }
  # git itself refuses `feature` next to `feature/*`, and says why
  assert_contains "$out" "cannot lock ref" "only feature/b: should try to create feature" || return 1
  git branch feature/a
  out=$("$WTCODE" feature pwd 2>&1) && { echo "  expected failure, got: $out" >&2; return 1; }
  assert_contains "$out" "cannot lock ref" "feature/a and feature/b: should try to create feature"
}

test_remote_name_finds_drifted_local_branch() {
  local dir=$1 out
  git remote add origin "$dir"
  git update-ref refs/remotes/origin/feature HEAD
  git worktree add -q "$GIT_WORKTREE_ROOT/other" -b feature
  out=$("$WTCODE" origin/feature pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/other" "$out" "origin/feature should cd to where local feature is checked out"
}

###############################################################################
# tests for trailing-colon parsing (commit a80608f)
###############################################################################

test_trailing_colon_forces_new_branch() {
  local dir=$1
  local out
  out=$("$WTCODE" newbranch: pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/newbranch" "$out" "trailing : should create new worktree" || return 1
  assert_eq "newbranch" "$(git -C "$GIT_WORKTREE_ROOT/newbranch" branch --show-current)" \
    "trailing : should produce a branch named without the colon"
}

test_leading_colon_still_works() {
  local dir=$1
  local out
  out=$("$WTCODE" :newbranch pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/newbranch" "$out" "leading : regression"
}

test_multi_colons_both_sides() {
  local dir=$1
  local out
  out=$("$WTCODE" :::newbranch::: pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/newbranch" "$out" ":::name::: should strip all colons"
}

test_only_colons_errors() {
  local dir=$1
  local out rc=0
  out=$("$WTCODE" ::: pwd 2>&1) || rc=$?
  if [[ $rc -eq 0 ]]; then
    echo "  $(red FAIL): expected non-zero exit on bare colons" >&2
    return 1
  fi
  assert_contains "$out" "non-empty branch name" "should mention branch name requirement"
}

###############################################################################
# tests for numbered-suffix fallback (commit ba049cc)
###############################################################################

test_dir_holding_other_branch_uses_suffix() {
  local dir=$1
  # foo/ exists holding branch 'occupant', no branch named foo anywhere
  git worktree add -q "$GIT_WORKTREE_ROOT/foo" -b occupant
  local out
  out=$("$WTCODE" foo pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/foo-2" "$out" "should pick foo-2 instead of stealing foo/" || return 1
  assert_eq "foo" "$(git -C "$GIT_WORKTREE_ROOT/foo-2" branch --show-current)" \
    "foo-2/ should hold the foo branch" || return 1
  assert_eq "occupant" "$(git -C "$GIT_WORKTREE_ROOT/foo" branch --show-current)" \
    "foo/ should still hold the occupant branch (untouched)"
}

test_suffix_skips_occupied_n() {
  local dir=$1
  git worktree add -q "$GIT_WORKTREE_ROOT/foo" -b occupant
  git worktree add -q "$GIT_WORKTREE_ROOT/foo-2" -b occupant2
  local out
  out=$("$WTCODE" foo pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/foo-3" "$out" "should skip occupied foo-2 and pick foo-3"
}

test_after_suffix_resolves_via_precheck() {
  local dir=$1
  git worktree add -q "$GIT_WORKTREE_ROOT/foo" -b occupant
  "$WTCODE" foo pwd >/dev/null 2>&1   # creates foo-2/ with branch foo
  local out
  out=$("$WTCODE" foo pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/foo-2" "$out" "second invocation should resolve via branch pre-check"
}

###############################################################################
# regression: basic creation paths
###############################################################################

test_new_branch_default() {
  local dir=$1
  local out
  out=$("$WTCODE" :brandnew pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/brandnew" "$out" "new branch should land in matching dir" || return 1
  assert_eq "brandnew" "$(git -C "$GIT_WORKTREE_ROOT/brandnew" branch --show-current)" \
    "new branch should be checked out"
}

test_existing_branch_not_checked_out_anywhere() {
  local dir=$1
  git branch dormant
  local out
  out=$("$WTCODE" dormant pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/dormant" "$out" "existing dormant branch should get its own worktree" || return 1
  assert_eq "dormant" "$(git -C "$GIT_WORKTREE_ROOT/dormant" branch --show-current)"
}

test_branch_sharing_a_tag_name_is_not_reset() {
  local dir=$1 tip
  git tag v2
  git checkout -q -b v2
  git commit -q --allow-empty -m work
  tip=$(git rev-parse HEAD)
  git checkout -q main
  "$WTCODE" v2 true >/dev/null 2>&1
  assert_eq "$tip" "$(git rev-parse refs/heads/v2)" "branch v2 must keep its commits" || return 1
  assert_eq v2 "$(git -C "$GIT_WORKTREE_ROOT/v2" branch --show-current)" "should check out branch v2"
}

test_tag_argument_is_just_a_new_branch_name() {
  local dir=$1
  git tag v1.0
  git commit -q --allow-empty -m later
  "$WTCODE" v1.0 true >/dev/null 2>&1
  assert_eq "$(git rev-parse main)" "$(git rev-parse refs/heads/v1-0)" \
    "new branch should fork from the default base, not the tag"
}

test_head_argument_is_refused() {
  local dir=$1
  git remote add origin "$dir"
  git update-ref refs/remotes/origin/main HEAD
  git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  "$WTCODE" HEAD true >/dev/null 2>&1 && return 1
  "$WTCODE" origin/head true >/dev/null 2>&1 && return 1
  assert_eq "" "$(git for-each-ref refs/heads/head)" "no branch named head"
}

test_slash_in_new_branch_name() {
  local dir=$1
  local out
  out=$("$WTCODE" :fix/foo pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/fix/foo" "$out" "slash should nest the worktree dir" || return 1
  assert_eq "fix/foo" "$(git -C "$GIT_WORKTREE_ROOT/fix/foo" branch --show-current)" \
    "slash should be preserved in branch name" || return 1
  out=$("$WTCODE" ":Security/Bar Something//blah" pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/security/bar-something/blah" "$out" \
    "free-form text around slashes should be sanitized"
}

###############################################################################
# tests for interactive picker support (scope/order/base/state)
###############################################################################

--picker-repo() {
  git branch zeta
  git worktree add -q "$GIT_WORKTREE_ROOT/wt1" -b wt1
  git init -q --bare "$1/remote.git"
  git remote add origin "$1/remote.git"
  git branch alpha && git push -q origin main alpha && git branch -q -D alpha
  git fetch -q origin
}

--header() { "$WTCODE" --fzf-header "$1" | sed $'s/\x1b\\[[0-9;]*m//g'; }   # without bold escapes
--names() { "$WTCODE" --list-branches "$@" | cut -f1 | tr '\n' ' '; }

test_list_scopes() {
  local dir=$1
  --picker-repo "$dir"
  assert_eq "main wt1 zeta origin/alpha " "$(--names all)" "all" || return 1
  assert_eq "main wt1 " "$(--names worktree)" "worktree" || return 1
  assert_eq "main wt1 zeta " "$(--names local)" "local" || return 1
  assert_eq "origin/alpha " "$(--names remote)" "remote"
}

test_list_orders() {
  local dir=$1
  --picker-repo "$dir"
  assert_eq "origin/alpha main wt1 zeta " "$(--names all name)" "by name alone: alpha < main" || return 1
  assert_eq "main origin/alpha wt1 zeta " "$(--names all full)" "by remote/name" || return 1
  # remote part is muted as a prefix by default, and as a suffix when sorting by name
  local shown
  shown=$("$WTCODE" --list-branches remote recent | cut -f2 | sed $'s/\x1b\\[[0-9;]*m//g')
  assert_contains "$shown" "origin/alpha" "remote/ prefix" || return 1
  shown=$("$WTCODE" --list-branches remote name | cut -f2 | sed $'s/\x1b\\[[0-9;]*m//g')
  assert_contains "$shown" "alpha (origin)" "name (remote) suffix"
}

test_unexpected_worktree_dir_shown_and_searchable() {
  local dir=$1 plain='s/\x1b\[[0-9;]*m//g' out
  git worktree add -q "$GIT_WORKTREE_ROOT/old-dir" -b feat
  git worktree add -q "$GIT_WORKTREE_ROOT/same" -b same
  git branch plain
  out=$("$WTCODE" --list-branches all recent | cut -f2 | sed $'s/\x1b\\[[0-9;]*m//g')
  assert_contains "$out" "feat" "branch" || return 1
  assert_contains "$(grep '^[+ *] feat' <<< "$out")" "@ old-dir" "worktree dir shown on the same row (all)" || return 1
  [[ $(grep '^[+ *] same' <<< "$out") != *"@"* ]] || { echo "  dir shown although equal to the branch name" >&2; return 1; }
  [[ $(grep '^[+ *] plain' <<< "$out") != *"@"* ]] || { echo "  dir shown for a branch without a worktree" >&2; return 1; }
  out=$("$WTCODE" --list-branches worktree recent | cut -f2 | sed $'s/\x1b\\[[0-9;]*m//g')
  assert_contains "$out" "@ old-dir" "worktree scope shows it too" || return 1
  out=$("$WTCODE" --list-branches local recent | cut -f2 | sed $'s/\x1b\\[[0-9;]*m//g')
  [[ $out != *"@ old-dir"* ]] || { echo "  dir shown in the local (branches only) scope" >&2; return 1; }
  # a worktree outside both the main checkout and the root shows its (~-abbreviated) path
  mkdir "$dir/ext"; git worktree add -q "$dir/ext/elsewhere" -b away
  assert_contains "$("$WTCODE" --list-branches all recent | cut -f2 | sed $'s/\x1b\\[[0-9;]*m//g' | grep '^[+ *] away')" "@ ~/ext/elsewhere" "path shown outside the usual places" || return 1
  # the main checkout is recognized: nothing shown
  [[ $(grep '^[+ *] main' <<< "$("$WTCODE" --list-branches all recent | cut -f2 | sed $'s/\x1b\\[[0-9;]*m//g')") != *"@"* ]] || { echo "  dir shown for the main checkout" >&2; return 1; }
  # selecting still returns the branch name, whatever matched
  assert_eq "feat" "$("$WTCODE" --list-branches all recent | grep -a 'feat' | head -1 | cut -f1)" "row id stays the branch"
}

test_name_column_width_follows_terminal() {
  local dir=$1 long=drifted-directory-with-a-rather-long-name-for-this-worktree out w
  git worktree add -q "$GIT_WORKTREE_ROOT/$long" -b short
  git branch -q another-quite-long-branch-name-that-needs-some-room-to-be-shown-in-full
  git worktree add -q "$GIT_WORKTREE_ROOT/x" -b "$(printf 'n%.0s' {1..70})"
  local plain=$'s/\x1b\\[[0-9;]*m//g'
  # narrow (preview below): the dir is cut at its start, and every name field fills the list pane (60 - 6)
  out=$(FZF_COLUMNS=60 "$WTCODE" --list-branches all recent | cut -f2 | sed "$plain")
  assert_contains "$(grep '^[+ *] short' <<< "$out")" "@ .." "long dir cut at its start when narrow" || return 1
  while IFS= read -r line; do
    [[ ${#line} == 56 ]] || { echo "  name field is ${#line} wide, not 56 (indicator + 54 = 60 - 6): '$line'" >&2; return 1; }
  done <<< "$out"
  # wide: the dir is shown in full
  out=$(FZF_COLUMNS=300 "$WTCODE" --list-branches all recent | cut -f2 | sed "$plain")
  assert_contains "$(grep '^[+ *] short' <<< "$out")" "@ $long" "full dir name when there is space" || return 1
  # when the dir is too long, the name keeps at least 20 chars and the column does not overflow
  out=$(FZF_COLUMNS=300 "$WTCODE" --list-branches all recent | cut -f2 | sed "$plain" | grep '^[+ *] nnnn')
  assert_contains "$out" "nnnnnnnnnnnnnnnnnnnn" "name keeps room" || return 1
}

test_base_labels_and_header() {
  local dir=$1 d
  --picker-repo "$dir"; git remote set-head origin main >/dev/null
  assert_eq "origin/main (default)" "$("$WTCODE" --base-label default)" "default is origin/HEAD, named exactly" || return 1
  assert_eq "main (current)" "$("$WTCODE" --base-label current)" "current branch" || return 1
  assert_eq "default current" "$("$WTCODE" --base-modes | tr '\n' ' ' | sed 's/ $//')" "origin/HEAD isn't offered twice" || return 1
  assert_eq "side/x (default)" "$(WTCODE_BASE_REF=side/x "$WTCODE" --base-label default)" "explicit base" || return 1
  d=$("$WTCODE" --fzf-init)
  # ^r is always shown, and alt-enter is hinted
  assert_contains "$(--header "$d")" "^r branch from: origin/main (default)" "^r always visible" || return 1
  assert_contains "$(--header "$d")" "alt-enter: create new worktree" "alt-enter hint" || return 1
  : > "$d/updating"   # ^l pressed: only that spot changes, the rest of the header stays
  assert_contains "$(--header "$d")" "^l updating remotes..." "inline update indicator" || return 1
  assert_contains "$(--header "$d")" "^s scope: all branches" "rest of the header stays while updating" || return 1
  rm "$d/updating"
  "$WTCODE" --fzf-cycle "$d" base
  assert_contains "$(--header "$d")" "^r branch from: main (current)" "label follows ^r"
}

test_fzf_cycle_and_state() {
  local dir=$1 d
  export WTCODE_STATE_FILE=$dir/state
  --picker-repo "$dir"; git remote set-head origin main >/dev/null   # so a "current" base is distinct
  d=$("$WTCODE" --fzf-init)
  assert_eq "all recent default" "$(cat "$d/scope" "$d/order" "$d/base" | tr '\n' ' ' | sed 's/ $//')" "defaults" || return 1
  "$WTCODE" --fzf-cycle "$d" scope; "$WTCODE" --fzf-cycle "$d" scope
  assert_eq "local" "$(<"$d/scope")" "scope cycles all->worktree->local" || return 1
  assert_contains "$(cat "$dir/state")" "scope=local" "a change is saved as soon as it's made (no commit needed)" || return 1
  "$WTCODE" --fzf-cycle "$d" base
  assert_eq "current" "$(<"$d/base")" "base cycles default->current" || return 1
  "$WTCODE" --fzf-cycle "$d" order; "$WTCODE" --fzf-cycle "$d" order; "$WTCODE" --fzf-cycle "$d" order
  assert_eq "recent" "$(<"$d/order")" "order wraps around" || return 1
  "$WTCODE" --fzf-cycle "$d" scope
  # commit remembers; a fresh session starts from it, env vars win over it
  "$WTCODE" --state-save scope=local base=current
  d=$("$WTCODE" --fzf-init)
  assert_eq "local current" "$(<"$d/scope") $(<"$d/base")" "remembered" || return 1
  d=$(WTCODE_BRANCH_SCOPE=remote WTCODE_BASE_REF=origin/main "$WTCODE" --fzf-init)
  assert_eq "remote default" "$(<"$d/scope") $(<"$d/base")" "env overrides remembered"
}

test_history_and_tool_picker_state() {
  local dir=$1 d
  export WTCODE_STATE_FILE=$dir/state
  source <(sed -n '/^--history-file()/,/^}/p;/^--history-add()/,/^}/p' "$WTCODE")
  --history-add "claude --resume"; --history-add "aider"; --history-add "claude --resume"
  assert_eq "claude --resume aider" "$(tr '\n' ' ' < "$dir/state.cmds" | sed 's/ $//')" "MRU, deduped" || return 1
  d=$(WTCODE_TOOL="vim -R" "$WTCODE" --fzf-init)
  assert_eq "vim -R" "$(<"$d/tool")" "WTCODE_TOOL seeds the tool, args included"
  d=$(WTCODE_CMD="vim -R" "$WTCODE" --fzf-init)
  assert_eq "vim -R" "$(<"$d/tool")" "deprecated WTCODE_CMD still seeds the tool"
}

test_tmux_version_gate() {
  local dir=$1 v
  mkdir "$dir/bin"
  for v in "3.8:0" "3.3a:0" "next-3.4:0" "3.2a:1" "2.9:1" "4.0:0"; do
    printf '#!/bin/sh\necho "tmux %s"\n' "${v%:*}" > "$dir/bin/tmux"; chmod +x "$dir/bin/tmux"
    local got=0
    ( PATH="$dir/bin:$PATH"; source <(sed -n '/^--tmux-at-least()/,/^}/p' "$WTCODE"); --tmux-at-least 3 3 ) || got=1
    assert_eq "${v#*:}" "$got" "tmux ${v%:*} supports popup env (-e)" || return 1
  done
}

# a stand-in for fzf: drains the list, optionally acts like alt-enter was pressed,
# then prints what fzf --print-query would: the query, then the selection
--fake-fzf() {
  local bin=$1/bin; mkdir -p "$bin"
  cat > "$bin/fzf" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
dir=$(printf '%s\n' "$@" | grep -o -m1 'fzf-cycle [^ ]*' | head -1 | cut -d' ' -f2)
[[ -z ${STUB_ALT_ENTER-} ]] || : > "$dir/force_new"
printf '%s\n' "$STUB_QUERY"
[[ -z ${STUB_PICK-} ]] || printf '%s\tx\ty\n' "$STUB_PICK"
STUB
  chmod +x "$bin/fzf"
}

test_alt_enter_creates_typed_name() {
  local dir=$1 out
  git branch zeta
  --fake-fzf "$dir"
  out=$(PATH="$dir/bin:$PATH" STUB_ALT_ENTER=1 STUB_QUERY=fresh STUB_PICK=zeta "$WTCODE" --exec pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/fresh" "$out" "alt-enter creates the typed name even with a highlighted match" || return 1
  assert_eq "fresh" "$(git -C "$GIT_WORKTREE_ROOT/fresh" branch --show-current)" || return 1
  # a typed name matching an existing branch is still created fresh with alt-enter
  out=$(PATH="$dir/bin:$PATH" STUB_ALT_ENTER=1 STUB_QUERY=zeta-2 STUB_PICK=zeta "$WTCODE" --exec pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/zeta-2" "$out" "alt-enter: new name" || return 1
  out=$(PATH="$dir/bin:$PATH" STUB_QUERY=zet STUB_PICK=zeta "$WTCODE" --exec pwd 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/zeta" "$out" "without alt-enter the selection wins over the query"
}

test_picked_tool_is_remembered_even_if_main_picker_is_canceled() {
  local dir=$1 d
  export WTCODE_STATE_FILE=$dir/state
  --fake-fzf "$dir"
  d=$("$WTCODE" --fzf-init)
  # (an installed command, since a remembered tool must still exist to be the default)
  # the nested picker returns just the typed text; nothing launches afterwards
  PATH="$dir/bin:$PATH" STUB_QUERY="pwd -P" "$WTCODE" --fzf-pick-tool "$d"
  assert_eq "pwd -P" "$(<"$d/tool")" "session value" || return 1
  assert_contains "$(cat "$dir/state")" "tool=pwd -P" "saved to state without a commit" || return 1
  assert_eq "pwd -P" "$(head -1 "$dir/state.cmds")" "and to the command history" || return 1
  assert_eq "pwd -P" "$("$WTCODE" --fzf-init | { read -r x; <"$x/tool" cat; })" "next picker starts on it"
}

test_split_command() {
  local dir=$1 got
  source <(sed -n '/^--split-command()/,/^}/p' "$WTCODE")
  got=$(--split-command "claude --append-system-prompt \"it's fine\" a\\ b 'x  y' \"\"" | tr '\0' '|')
  assert_eq "claude|--append-system-prompt|it's fine|a b|x  y||" "$got" "quotes, escapes, empty arg" || return 1
  assert_eq "" "$(--split-command "   " | tr '\0' '|')" "blank gives no words" || return 1
  assert_eq "-n|foo|" "$(--split-command "-n foo" | tr '\0' '|')" "leading dash words"
}

test_blank_tool_falls_back_to_default() {
  local dir=$1 bin out
  bin=$(--fake-claude-bin)
  out=$(PATH="$bin:$PATH" WTCODE_PICKED_TOOL=" " "$WTCODE" :blanktool 2>/dev/null | tail -1)
  assert_eq "$GIT_WORKTREE_ROOT/blanktool" "$out" "a whitespace-only picked tool must not break the launch"
}

test_echo_hostile_tool_text_is_kept_verbatim() {
  local dir=$1
  export WTCODE_STATE_FILE=$dir/state
  "$WTCODE" --history-add "-n foo"; "$WTCODE" --state-save "tool=-e"
  assert_eq "-n foo" "$(head -1 "$dir/state.cmds")" "history keeps echo-looking text" || return 1
  assert_contains "$(cat "$dir/state")" "tool=-e" "state keeps it too"
}

test_base_flag_is_not_exported_to_the_tool() {
  local dir=$1
  git branch side
  assert_eq "unset" "$("$WTCODE" --base side :noleak sh -c 'echo ${WTCODE_BASE_REF-unset}' 2>/dev/null | tail -1)" \
    "the picker's callbacks get the base explicitly; a launched tool must not inherit it"
}

test_explicit_sha_base_is_labeled_as_given() {
  local dir=$1 sha
  sha=$(git rev-parse HEAD)
  assert_eq "$sha (default)" "$(WTCODE_BASE_REF=$sha "$WTCODE" --base-label default)" "an explicit sha is not mistaken for the HEAD fallback"
}

test_cycling_scope_clears_the_updating_marker() {
  local dir=$1 d
  d=$("$WTCODE" --fzf-init); : > "$d/updating"
  "$WTCODE" --fzf-cycle "$d" base;  [[ -e $d/updating ]] || { echo "  ^r cleared it" >&2; return 1; }
  "$WTCODE" --fzf-cycle "$d" scope; [[ ! -e $d/updating ]] || { echo "  scope reload left the marker" >&2; return 1; }
}

test_worktree_root_is_compared_canonically() {
  local dir=$1 out
  git worktree add -q "$GIT_WORKTREE_ROOT/feat" -b feat
  ln -s "$GIT_WORKTREE_ROOT" "$dir/lnk"
  for root in "$GIT_WORKTREE_ROOT/" "$dir/lnk"; do
    out=$(GIT_WORKTREE_ROOT=$root "$WTCODE" --list-branches all recent | cut -f2 | sed $'s/\x1b\\[[0-9;]*m//g' | grep '^[+ *] feat')
    [[ $out != *"@"* ]] || { echo "  root '$root' not recognized: $out" >&2; return 1; }
  done
}

test_state_untouched_by_noninteractive_runs() {
  local dir=$1
  export WTCODE_STATE_FILE=$dir/state
  "$WTCODE" :foo pwd >/dev/null 2>&1
  [[ ! -e $dir/state ]] || { echo "  state file written by a non-interactive run" >&2; return 1; }
}

test_base_ref_env_and_flag() {
  local dir=$1
  git checkout -q -b side && git commit -q --allow-empty -m side-only && git checkout -q main
  WTCODE_BASE_REF=side "$WTCODE" :fromenv true >/dev/null 2>&1
  assert_eq "side-only" "$(git log -1 --format=%s fromenv)" "WTCODE_BASE_REF" || return 1
  "$WTCODE" --base side :fromflag true >/dev/null 2>&1
  assert_eq "side-only" "$(git log -1 --format=%s fromflag)" "--base REF" || return 1
  "$WTCODE" --base=side :fromflag2 true >/dev/null 2>&1
  assert_eq "side-only" "$(git log -1 --format=%s fromflag2)" "--base=REF" || return 1
  "$WTCODE" :fromdefault true >/dev/null 2>&1
  assert_eq "initial" "$(git log -1 --format=%s fromdefault)" "unchanged default"
}

###############################################################################
# tests for .claude/settings.json symlinking (provisioning only for claude)
###############################################################################

test_provisions_claude_settings_symlinks() {
  local dir=$1
  mkdir -p "$dir/.claude"
  echo '{"main":"settings"}' >"$dir/.claude/settings.json"
  echo '{"main":"local"}' >"$dir/.claude/settings.local.json"

  local bin; bin=$(--fake-claude-bin)
  PATH="$bin:$PATH" "$WTCODE" newbranch claude >/dev/null 2>&1
  rm -rf "$bin"

  local wt="$GIT_WORKTREE_ROOT/newbranch"
  assert_eq "$dir/.claude/settings.json" "$(readlink "$wt/.claude/settings.json")" \
    "settings.json should be symlinked to the main worktree's copy" || return 1
  assert_eq "$dir/.claude/settings.local.json" "$(readlink "$wt/.claude/settings.local.json")" \
    "settings.local.json should be symlinked to the main worktree's copy"
}

test_provisions_claude_settings_skips_existing_file() {
  local dir=$1
  mkdir -p "$dir/.claude"
  echo '{"main":"settings"}' >"$dir/.claude/settings.json"
  echo '{"main":"local"}' >"$dir/.claude/settings.local.json"

  # simulate the worktree already having settings.local.json provisioned some
  # other way (e.g. git-tracked, or a post-checkout hook) BEFORE wtcode runs
  git worktree add -q "$GIT_WORKTREE_ROOT/pre" -b pre
  mkdir -p "$GIT_WORKTREE_ROOT/pre/.claude"
  echo '{"worktree":"local"}' >"$GIT_WORKTREE_ROOT/pre/.claude/settings.local.json"

  local bin; bin=$(--fake-claude-bin)
  PATH="$bin:$PATH" "$WTCODE" pre claude >/dev/null 2>&1
  rm -rf "$bin"

  local wt="$GIT_WORKTREE_ROOT/pre"
  if [[ -L "$wt/.claude/settings.local.json" ]]; then
    echo "  $(red FAIL): pre-existing settings.local.json must not be replaced with a symlink" >&2
    return 1
  fi
  assert_eq '{"worktree":"local"}' "$(cat "$wt/.claude/settings.local.json")" \
    "pre-existing settings.local.json content must be untouched" || return 1
  assert_eq "$dir/.claude/settings.json" "$(readlink "$wt/.claude/settings.json")" \
    "settings.json (not pre-existing) should still get symlinked"
}

test_provisions_claude_gitignore_when_needed() {
  local dir=$1
  mkdir -p "$dir/.claude"
  echo '{}' >"$dir/.claude/settings.json"

  local bin; bin=$(--fake-claude-bin)
  PATH="$bin:$PATH" "$WTCODE" newbranch claude >/dev/null 2>&1
  rm -rf "$bin"

  local wt="$GIT_WORKTREE_ROOT/newbranch"
  local gi="$wt/.claude/.gitignore"
  [[ -f $gi ]] || { echo "  $(red FAIL): .claude/.gitignore should have been created" >&2; return 1; }
  assert_contains "$(cat "$gi")" "settings.json" "generated .gitignore should cover settings.json" || return 1
  assert_contains "$(cat "$gi")" "settings.local.json" "generated .gitignore should cover settings.local.json"
}

test_provisions_claude_gitignore_skipped_when_already_ignored() {
  local dir=$1
  mkdir -p "$dir/.claude"
  echo '{}' >"$dir/.claude/settings.json"
  echo '.claude/' >"$dir/.gitignore"
  git add .gitignore
  git commit -q -m 'ignore .claude/'

  local bin; bin=$(--fake-claude-bin)
  PATH="$bin:$PATH" "$WTCODE" newbranch claude >/dev/null 2>&1
  rm -rf "$bin"

  local wt="$GIT_WORKTREE_ROOT/newbranch"
  assert_eq "$dir/.claude/settings.json" "$(readlink "$wt/.claude/settings.json")" \
    "settings.json should still be symlinked" || return 1
  if [[ -e "$wt/.claude/.gitignore" ]]; then
    echo "  $(red FAIL): .claude/.gitignore should not be created when already covered by an ignore rule" >&2
    return 1
  fi
  return 0
}

test_provisions_claude_settings_safe_with_existing_claude_dir() {
  local dir=$1
  mkdir -p "$dir/.claude"
  echo '{}' >"$dir/.claude/settings.json"

  git worktree add -q "$GIT_WORKTREE_ROOT/pre" -b pre
  mkdir -p "$GIT_WORKTREE_ROOT/pre/.claude/commands"
  echo '# my command' >"$GIT_WORKTREE_ROOT/pre/.claude/commands/foo.md"

  local bin; bin=$(--fake-claude-bin)
  PATH="$bin:$PATH" "$WTCODE" pre claude >/dev/null 2>&1
  rm -rf "$bin"

  local wt="$GIT_WORKTREE_ROOT/pre"
  assert_eq '# my command' "$(cat "$wt/.claude/commands/foo.md")" \
    "unrelated .claude/ content must be left untouched" || return 1
  assert_eq "$dir/.claude/settings.json" "$(readlink "$wt/.claude/settings.json")" \
    "settings.json should still be symlinked in alongside existing content"
}

test_provisions_claude_settings_idempotent_rerun() {
  local dir=$1
  mkdir -p "$dir/.claude"
  echo '{}' >"$dir/.claude/settings.json"

  local bin; bin=$(--fake-claude-bin)
  PATH="$bin:$PATH" "$WTCODE" newbranch claude >/dev/null 2>&1
  local rc=0
  PATH="$bin:$PATH" "$WTCODE" newbranch claude >/dev/null 2>&1 || rc=$?
  rm -rf "$bin"

  if [[ $rc -ne 0 ]]; then
    echo "  $(red FAIL): second run should not error" >&2
    return 1
  fi
  local wt="$GIT_WORKTREE_ROOT/newbranch"
  assert_eq "$dir/.claude/settings.json" "$(readlink "$wt/.claude/settings.json")" \
    "settings.json symlink should be unchanged after rerun" || return 1
  assert_eq "1" "$(grep -c settings.json "$wt/.claude/.gitignore")" \
    ".gitignore should not accumulate duplicate entries across reruns"
}

test_provisions_trust_flags_in_claude_json() {
  local dir=$1
  echo '{"projects":{}}' >"$HOME/.claude.json"

  local bin; bin=$(--fake-claude-bin)
  PATH="$bin:$PATH" "$WTCODE" newbranch claude >/dev/null 2>&1
  rm -rf "$bin"

  local wt="$GIT_WORKTREE_ROOT/newbranch"
  local entry
  entry=$(jq -c --arg p "$wt" '.projects[$p]' "$HOME/.claude.json")
  assert_contains "$entry" '"hasTrustDialogAccepted":true' "trust dialog flag should be set" || return 1
  assert_contains "$entry" '"hasCompletedProjectOnboarding":true' "project onboarding flag should be set"
}

test_trust_flags_not_overwritten_if_entry_exists() {
  local dir=$1
  local wt="$GIT_WORKTREE_ROOT/newbranch"
  # can't know wt's realpath before wtcode creates it, so pre-seed by branch
  # name it will resolve to, matching how wtcode computes worktree_path
  jq -n --arg p "$wt" '{projects: {($p): {hasTrustDialogAccepted: false}}}' >"$HOME/.claude.json"

  local bin; bin=$(--fake-claude-bin)
  PATH="$bin:$PATH" "$WTCODE" newbranch claude >/dev/null 2>&1
  rm -rf "$bin"

  local entry
  entry=$(jq -c --arg p "$wt" '.projects[$p]' "$HOME/.claude.json")
  assert_eq '{"hasTrustDialogAccepted":false}' "$entry" \
    "an existing project entry must not be touched, even if incomplete"
}

# --mode FILE -- its permissions, e.g. -rw-------
--mode() { ls -l "$1" | cut -c1-10; }

test_trust_keeps_symlinked_claude_json_and_its_mode() {
  local dir=$1
  # a dotfiles setup, through a chain of relative links
  mkdir "$dir/dotfiles"
  echo '{"keep":"me","projects":{}}' >"$dir/dotfiles/claude.json"
  chmod 600 "$dir/dotfiles/claude.json"
  ln -s claude.json "$dir/dotfiles/link"
  ln -s dotfiles/link "$HOME/.claude.json"

  local bin; bin=$(--fake-claude-bin)
  PATH="$bin:$PATH" "$WTCODE" newbranch claude >/dev/null 2>&1
  rm -rf "$bin"

  assert_eq dotfiles/link "$(readlink "$HOME/.claude.json")" "~/.claude.json stays a symlink" || return 1
  assert_eq claude.json "$(readlink "$dir/dotfiles/link")" "the link it points to stays too" || return 1
  assert_eq "me true" "$(jq -r --arg p "$GIT_WORKTREE_ROOT/newbranch" \
    '"\(.keep) \(.projects[$p].hasTrustDialogAccepted)"' "$dir/dotfiles/claude.json")" \
    "the target is updated" || return 1
  assert_eq -rw------- "$(--mode "$dir/dotfiles/claude.json")" "mode is kept" || return 1
  assert_eq "claude.json link" "$(echo $(ls -A "$dir/dotfiles"))" "no temp file or lock left"
}

test_trust_from_parallel_launches_is_not_lost() {
  local dir=$1 i n=8
  # big enough that the launches' read-modify-writes overlap
  jq -n '{projects: ([range(300) | {key: "/p/\(.)", value: {x: ("x" * 500)}}] | from_entries)}' \
    >"$HOME/.claude.json"
  for ((i = 1; i <= n; i++)); do "$WTCODE" ":b$i" true >/dev/null 2>&1; done

  local bin; bin=$(--fake-claude-bin)
  for ((i = 1; i <= n; i++)); do PATH="$bin:$PATH" "$WTCODE" "b$i" claude >/dev/null 2>&1 & done
  wait
  rm -rf "$bin"

  for ((i = 1; i <= n; i++)); do
    assert_eq true "$(jq --arg p "$GIT_WORKTREE_ROOT/b$i" '.projects[$p].hasTrustDialogAccepted' "$HOME/.claude.json")" \
      "b$i should be trusted" || return 1
  done
  assert_eq $((300 + n)) "$(jq '.projects | length' "$HOME/.claude.json")" "other entries are kept"
}

test_trust_leaves_an_unparsable_claude_json_alone() {
  local dir=$1 out
  echo '{"projects":' >"$HOME/.claude.json"

  local bin; bin=$(--fake-claude-bin)
  out=$(PATH="$bin:$PATH" "$WTCODE" newbranch claude 2>&1)
  rm -rf "$bin"

  assert_eq '{"projects":' "$(cat "$HOME/.claude.json")" "file is untouched" || return 1
  assert_contains "$out" "could not update" "says so" || return 1
  assert_contains "$out" "$GIT_WORKTREE_ROOT/newbranch" "claude still launches" || return 1
  assert_eq "" "$(ls -A "$HOME" | grep wtcode)" "no temp file or lock left"
}

test_trust_gives_up_at_once_in_a_read_only_dir() {
  local dir=$1 out
  mkdir "$dir/ro"
  echo '{"projects":{}}' >"$dir/ro/claude.json"
  ln -s ro/claude.json "$HOME/.claude.json"
  chmod 500 "$dir/ro"

  local bin; bin=$(--fake-claude-bin)
  out=$(PATH="$bin:$PATH" "$WTCODE" newbranch claude 2>&1)
  rm -rf "$bin"
  chmod 700 "$dir/ro"

  assert_contains "$out" "cannot write next to" "says why, not that it is locked" || return 1
  assert_contains "$out" "$GIT_WORKTREE_ROOT/newbranch" "claude still launches"
}

test_no_provisioning_for_non_claude_tools() {
  local dir=$1
  mkdir -p "$dir/.claude"
  echo '{}' >"$dir/.claude/settings.json"
  echo '{}' >"$dir/.claude/settings.local.json"

  "$WTCODE" newbranch pwd >/dev/null 2>&1

  local wt="$GIT_WORKTREE_ROOT/newbranch"
  if [[ -e "$wt/.claude/settings.json" || -e "$wt/.claude/settings.local.json" || -e "$wt/.claude/.gitignore" ]]; then
    echo "  $(red FAIL): .claude/ should not be provisioned when launching a non-claude tool" >&2
    return 1
  fi
  return 0
}

###############################################################################
# tests for --detached (a private tmux server under the test's TMUX_TMPDIR)
###############################################################################

# --private-tmux DIR -- this test's own tmux server, which `tmux` reaches by
# default from here on; prints nothing. (SHELL=/bin/sh: the shell a window
# falls back to after its tool exits, kept quick and free of anyone's profile)
--private-tmux() {
  export TMUX_TMPDIR=$1/tmux; mkdir -p "$TMUX_TMPDIR"
  export SHELL=/bin/sh
  trap 'tmux kill-server 2>/dev/null' EXIT
}

# --wait-for FILE -- until a detached tool has written FILE (up to ~5s)
--wait-for() {
  local i
  for i in {1..50}; do [[ -s $1 ]] && return 0; perl -e 'select undef,undef,undef,0.1'; done
  echo "  $(red FAIL): timed out waiting for $1" >&2; return 1
}

# --recording-tool PATH OUT [THEN] -- a tool that records to OUT where it
# ran and what it got, then runs THEN. (detached tools are given by path:
# the window has its own environment)
--recording-tool() {
  printf '#!/usr/bin/env bash\n{ pwd; printf "%%s|" "$@"; echo; } > %q\n%s\n' "$2" "${3-}" > "$1"
  chmod +x "$1"
}

# the modes that type the command: a brief with all that typing would garble
# (tabs, newlines, !word) and far too long for the tty must arrive intact
test_typed_modes_deliver_a_long_multiline_arg() {
  local dir=$1 mode i
  --private-tmux "$dir"; export SHELL=/bin/bash
  mkdir "$dir/bin"; --recording-tool "$dir/bin/tool" "$dir/ran"
  for mode in send-keys new-window split-window; do
    for i in 3 600; do   # short enough to type but unsafe; and over tmux's ~16KB as well
      rm -f "$dir/ran"
      perl -e 'print qq(- it\x27s "quoted" \$HOME !bang\ttab 한글\n) x shift' $i > "$dir/brief.md"
      assert_eq "$i" "$(grep -c '!bang' "$dir/brief.md")" "(the brief itself)" || return 1
      printf 'WTCODE_TMUX_MODE=%s exec %q br-%s tool "$(cat %q)" 2>%q\n' "$mode" "$WTCODE" "$mode-$i" "$dir/brief.md" "$dir/err" > "$dir/go"
      PATH="$dir/bin:$PATH" tmux new-session -d -s "$mode-$i" -c "$dir"
      tmux send-keys -t "$mode-$i" "PATH=$dir/bin:\$PATH bash $dir/go" Enter
      # (the window's own PATH needn't have the tool: the server's does, as started here)
      --wait-for "$dir/ran" || { cat "$dir/err" >&2; return 1; }
      perl -e 'select undef,undef,undef,0.2'
      assert_eq "$GIT_WORKTREE_ROOT/br-$mode-$i
$(<"$dir/brief.md")|" "$(<"$dir/ran")" "$mode, $i lines: intact, in the worktree" || return 1
    done
  done
}

test_launch_script_is_kept_for_rerun_and_goes_with_the_worktree() {
  local dir=$1 wt=$GIT_WORKTREE_ROOT/again script
  --private-tmux "$dir"; export SHELL=/bin/bash
  mkdir "$dir/bin"; --recording-tool "$dir/bin/tool" "$dir/ran"
  printf 'WTCODE_TMUX_MODE=send-keys exec %q :again aliased $'"'two\\\\nlines'"'\n' "$WTCODE" > "$dir/go"
  echo "alias aliased='$dir/bin/tool via-alias'" > "$dir/.bash_profile"   # ($HOME is $dir)
  tmux new-session -d -s p -c "$dir"
  tmux send-keys -t p "bash $dir/go" Enter
  --wait-for "$dir/ran" || return 1
  script=$(ls "$dir"/.git/worktrees/again/wtcode-launch-*.sh) || return 1
  assert_eq "" "$(git -C "$wt" status --porcelain)" "invisible to git" || return 1
  perl -e 'select undef,undef,undef,0.3'; rm "$dir/ran"
  tmux send-keys -t p Up Enter
  --wait-for "$dir/ran" || return 1
  assert_eq "$wt
via-alias|two
lines|" "$(<"$dir/ran")" "up-arrow reruns the same command" || return 1
  git worktree remove "$wt" || return 1
  [[ ! -e $script ]] || { echo "  $(red FAIL): script outlived its worktree" >&2; return 1; }
}

test_detached_inside_tmux_starts_an_unselected_window() {
  local dir=$1 out long
  --private-tmux "$dir"
  tmux new-session -d -s mine -x 120 -y 40
  tmux new-session -d -s other   # the most recent: tmux's own guess
  export TMUX="$(tmux display -p -t mine '#{socket_path},#{pid},#{session_id}')" TMUX_PANE=$(tmux display -p -t mine '#{pane_id}')
  mkdir "$dir/bin"; --recording-tool "$dir/bin/tool" "$dir/ran"
  # a prompt far longer than a tty line buffer takes (MAX_CANON is 1024 on
  # macOS), and than a tmux command can carry (~16KB)
  long=$(printf 'word %.0s' {1..5000})
  out=$("$WTCODE" --detached :spin "$dir/bin/tool" "it's" $'two\nlines' "$long" 2>&1) ||
    { echo "  $(red FAIL): wtcode --detached failed: $out" >&2; return 1; }
  assert_contains "$out" "in tmux window mine:1 %" "says where it went" || return 1
  --wait-for "$dir/ran" || return 1
  assert_eq "$GIT_WORKTREE_ROOT/spin" "$(sed -n 1p "$dir/ran")" "ran in the new worktree" || return 1
  assert_eq "it's|two
lines|$long|" "$(sed -n '2,$p' "$dir/ran")" "args arrive intact, however long, newlines included" || return 1
  assert_eq "0 $TMUX_PANE" "$(tmux display -p -t mine '#{window_index} #{pane_id}')" "the current window/pane stays selected" || return 1
  assert_eq "spin" "$(tmux display -p -t mine:1 '#{window_name}')" "window named after the branch" || return 1
  # after the tool exits, the window stays open on a shell in the worktree
  perl -e 'select undef,undef,undef,0.3'
  assert_eq "2" "$(tmux list-windows -t mine | wc -l | tr -d ' ')" "window kept open after the tool exits"
}

test_detached_split_opens_an_unselected_pane() {
  local dir=$1 out
  --private-tmux "$dir"
  tmux new-session -d -s mine -x 120 -y 40
  tmux new-session -d -s other
  export TMUX="$(tmux display -p -t mine '#{socket_path},#{pid},#{session_id}')" TMUX_PANE=$(tmux display -p -t mine '#{pane_id}')
  mkdir "$dir/bin"; --recording-tool "$dir/bin/tool" "$dir/ran"; --recording-tool "$dir/bin/tool2" "$dir/ran2"
  out=$("$WTCODE" --detached --split :pane "$dir/bin/tool" "a b" 2>&1) ||
    { echo "  $(red FAIL): $out" >&2; return 1; }
  assert_contains "$out" "in tmux pane mine:0 %" "says where it went" || return 1
  --wait-for "$dir/ran" || return 1
  assert_eq "$GIT_WORKTREE_ROOT/pane" "$(sed -n 1p "$dir/ran")" "ran in the new worktree" || return 1
  assert_eq "a b|" "$(sed -n 2p "$dir/ran")" "args intact" || return 1
  assert_eq "1 2 $TMUX_PANE" "$(tmux display -p -t mine '#{session_windows} #{window_panes} #{pane_id}')" "a second pane in the same window, the current one still selected" || return 1
  # the env var does the same
  WTCODE_DETACHED=true WTCODE_TMUX_MODE=split-window "$WTCODE" :pane2 "$dir/bin/tool2" >/dev/null 2>&1 || return 1
  --wait-for "$dir/ran2" || return 1
  assert_eq "3" "$(tmux display -p -t mine '#{window_panes}')" "WTCODE_TMUX_MODE=split-window splits too"
}

# a split takes half the window across its edge: at the top, or on the right
# with --split=h; once the window is full, a new window instead. (not with
# --detached, which zooms a lone pane, hiding the layout)
test_split_spans_the_window_edge_and_always_fits() {
  local dir=$1 n out
  --private-tmux "$dir"
  tmux new-session -d -s wide -x 160 -y 20
  tmux new-session -d -s narrow -x 80 -y 20
  mkdir "$dir/bin"; --recording-tool "$dir/bin/tool" "$dir/ran"
  export TMUX="$(tmux display -p -t wide '#{socket_path},#{pid},#{session_id}')" TMUX_PANE=$(tmux display -p -t wide '#{pane_id}')
  "$WTCODE" --split=h :w "$dir/bin/tool" >/dev/null 2>&1 || return 1
  assert_eq "20 0" "$(tmux list-panes -t wide -F '#{pane_height} #{pane_left}' | grep -v ' 0$' | sed 's/ [0-9]*$/ 0/')" "full height, on the right" || return 1
  export TMUX_PANE=$(tmux display -p -t narrow '#{pane_id}')
  for n in 1 2 3 4; do   # a plain split of the caller's pane runs out by the 4th
    "$WTCODE" --split ":n$n" "$dir/bin/tool" >/dev/null 2>&1 ||
      { echo "  $(red FAIL): split $n failed" >&2; return 1; }
  done
  assert_eq "5 80" "$(tmux display -p -t narrow '#{window_panes}') $(tmux list-panes -t narrow -F '#{pane_width}' | sort -u)" "all full width" || return 1
  assert_eq "$TMUX_PANE" "$(tmux list-panes -t narrow -F '#{pane_bottom} #{pane_id}' | sort -n | tail -1 | cut -d' ' -f2)" "new panes go above the caller's" || return 1
  "$WTCODE" --split=x :bad true >/dev/null 2>&1 && { echo "  $(red FAIL): --split=x should be refused" >&2; return 1; }
  out=$(for n in 5 6 7 8; do "$WTCODE" --split ":n$n" "$dir/bin/tool" 2>&1 || echo FAILED; done)
  assert_contains "$out" "so a new window instead" "a full window gives way to a new one" || return 1
  [[ $out != *FAILED* ]] || { echo "  $(red FAIL): a launch failed: $out" >&2; return 1; }
  assert_eq "9" "$(tmux list-panes -s -t narrow | wc -l | tr -d ' ')" "every launch got a pane or window" || return 1
  # any other failure is shown, not turned into a window
  out=$(TMUX_PANE=%999 "$WTCODE" --split :stale "$dir/bin/tool" 2>&1) && { echo "  $(red FAIL): a bad pane should fail" >&2; return 1; }
  assert_contains "$out" "can't find pane" "tmux's own error" || return 1
  assert_eq "9" "$(tmux list-panes -s -t narrow | wc -l | tr -d ' ')" "and no window instead"
}

# what the caller sees stays as it was: a zoomed or lone pane is zoomed after
test_detached_split_keeps_a_zoomed_pane_zoomed() {
  local dir=$1
  --private-tmux "$dir"
  tmux new-session -d -s lone -x 120 -y 40
  export TMUX="$(tmux display -p -t lone '#{socket_path},#{pid},#{session_id}')" TMUX_PANE=$(tmux display -p -t lone '#{pane_id}')
  mkdir "$dir/bin"; --recording-tool "$dir/bin/tool" "$dir/ran"
  "$WTCODE" --detached --split :lone "$dir/bin/tool" >/dev/null 2>&1 || return 1
  assert_eq "1 2 $TMUX_PANE" "$(tmux display -p -t lone '#{window_zoomed_flag} #{window_panes} #{pane_id}')" "a lone pane: split, and zoomed on it" || return 1
  tmux new-session -d -s mine -x 120 -y 40
  tmux split-window -d -t mine
  export TMUX_PANE=$(tmux display -p -t mine '#{pane_id}')
  "$WTCODE" --detached --split :plain "$dir/bin/tool" >/dev/null 2>&1 || return 1
  assert_eq "0" "$(tmux display -p -t mine '#{window_zoomed_flag}')" "an unzoomed window stays unzoomed" || return 1
  tmux resize-pane -Z -t "$TMUX_PANE"
  "$WTCODE" --detached --split :zoomed "$dir/bin/tool" >/dev/null 2>&1 || return 1
  assert_eq "1 4 $TMUX_PANE" "$(tmux display -p -t mine '#{window_zoomed_flag} #{window_panes} #{pane_id}')" "split, still zoomed on the caller's pane"
}

test_split_without_detached_runs_in_the_new_pane() {
  local dir=$1 out
  --private-tmux "$dir"
  tmux new-session -d -s mine -x 120 -y 40
  export TMUX="$(tmux display -p -t mine '#{socket_path},#{pid},#{session_id}')" TMUX_PANE=$(tmux display -p -t mine '#{pane_id}')
  mkdir "$dir/bin"; --recording-tool "$dir/bin/tool" "$dir/ran"
  "$WTCODE" --split :sp "$dir/bin/tool" >/dev/null 2>&1 || return 1
  --wait-for "$dir/ran" || return 1
  assert_eq "$GIT_WORKTREE_ROOT/sp" "$(sed -n 1p "$dir/ran")" "ran in the new worktree" || return 1
  assert_eq "2" "$(tmux display -p -t mine '#{window_panes}')" "in a split pane" || return 1
  [[ $(tmux display -p -t mine '#{pane_id}') != "$TMUX_PANE" ]] || { echo "  $(red FAIL): the new pane should be selected" >&2; return 1; }
}

# typed into the caller's pane, or a new one next to it, even when the
# session's current window is another one
test_tmux_modes_target_the_callers_pane() {
  local dir=$1 m ran
  --private-tmux "$dir"
  tmux new-session -d -s mine -x 120 -y 40
  export TMUX="$(tmux display -p -t mine '#{socket_path},#{pid},#{session_id}')" TMUX_PANE=$(tmux display -p -t mine '#{pane_id}')
  tmux new-window -t mine:   # now the current window
  tmux new-session -d -s other
  mkdir "$dir/bin"
  for m in send-keys split-window new-window; do
    --recording-tool "$dir/bin/$m" "$dir/ran.$m" "echo \$TMUX_PANE > $dir/pane.$m"
    WTCODE_TMUX_MODE=$m "$WTCODE" ":$m" "$dir/bin/$m" >/dev/null 2>&1 || return 1
    --wait-for "$dir/pane.$m" || return 1
  done
  assert_eq "$TMUX_PANE" "$(<"$dir/pane.send-keys")" "send-keys types into the caller's pane" || return 1
  assert_eq "mine:0" "$(tmux display -p -t "$(<"$dir/pane.split-window")" '#{session_name}:#{window_index}')" "split-window splits the caller's window" || return 1
  assert_eq "mine" "$(tmux display -p -t "$(<"$dir/pane.new-window")" '#{session_name}')" "new-window opens in the caller's session"
}

# --window: selected, and next to the caller's window rather than at the end
test_new_window_opens_right_after_the_callers() {
  local dir=$1
  --private-tmux "$dir"
  tmux new-session -d -s mine -n first -x 120 -y 40
  export TMUX="$(tmux display -p -t mine '#{socket_path},#{pid},#{session_id}')" TMUX_PANE=$(tmux display -p -t mine '#{pane_id}')
  tmux new-window -d -t mine: -n last
  mkdir "$dir/bin"; --recording-tool "$dir/bin/tool" "$dir/ran"
  "$WTCODE" --window :near "$dir/bin/tool" >/dev/null 2>&1 || return 1
  --wait-for "$dir/ran" || return 1
  assert_eq "$GIT_WORKTREE_ROOT/near" "$(sed -n 1p "$dir/ran")" "ran in the new worktree" || return 1
  assert_eq "first near* last" "$(tmux list-windows -t mine -F '#{window_name}#{?window_active,*,}' | xargs)" "right after the caller's, and selected" || return 1
  "$WTCODE" --detached :behind "$dir/bin/tool" >/dev/null 2>&1 || return 1
  assert_eq "first behind near* last" "$(tmux list-windows -t mine -F '#{window_name}#{?window_active,*,}' | xargs)" "detached: after the caller's too, not selected"
}

test_detached_window_survives_the_tool_being_interrupted() {
  local dir=$1 pane
  --private-tmux "$dir"
  tmux new-session -d -s mine
  export TMUX="$(tmux display -p '#{socket_path},#{pid},#{session_id}')" TMUX_PANE=$(tmux display -p '#{pane_id}')
  mkdir "$dir/bin"; --recording-tool "$dir/bin/tool" "$dir/ran" 'exec sleep 30'
  "$WTCODE" --detached :intr "$dir/bin/tool" >/dev/null 2>&1 || return 1
  --wait-for "$dir/ran" || return 1
  pane=$(tmux display -p -t mine:1 '#{pane_id}')
  tmux send-keys -t "$pane" C-c
  perl -e 'select undef,undef,undef,0.5'
  assert_eq "2" "$(tmux list-windows -t mine | wc -l | tr -d ' ')" "^C ends the tool, not the window" || return 1
  assert_eq "$GIT_WORKTREE_ROOT/intr" "$(tmux display -p -t "$pane" '#{pane_current_path}')" "left on a shell in the worktree"
}

test_detached_refuses_without_tmux_or_a_known_terminal() {
  local dir=$1 out rc=0
  --private-tmux "$dir"
  out=$("$WTCODE" --detached :nope true 2>&1) || rc=$?
  [[ $rc -ne 0 ]] || { echo "  $(red FAIL): --detached should refuse" >&2; return 1; }
  assert_contains "$out" "only works inside tmux or Terminal.app" "explains why" || return 1
  rc=0; TERM_PROGRAM=ghostty WTCODE_DETACHED=true "$WTCODE" --exec true >/dev/null 2>&1 || rc=$?
  [[ $rc -ne 0 ]] || { echo "  $(red FAIL): WTCODE_DETACHED with --exec should refuse too" >&2; return 1; }
  assert_eq "" "$(ls "$GIT_WORKTREE_ROOT")" "no worktree created" || return 1
  ! tmux ls &>/dev/null || { echo "  $(red FAIL): started a tmux server" >&2; return 1; }
}

test_detached_keeps_the_callers_env_out() {
  local dir=$1
  --private-tmux "$dir"
  tmux new-session -d -s mine
  export TMUX="$(tmux display -p '#{socket_path},#{pid},#{session_id}')" TMUX_PANE=$(tmux display -p '#{pane_id}')
  mkdir "$dir/bin"; --recording-tool "$dir/bin/tool" "$dir/ran" "env > $dir/env.tmp; mv $dir/env.tmp $dir/env"
  WTCODE_TEST_LEAK=1 "$WTCODE" --detached :in "$dir/bin/tool" >/dev/null 2>&1 || return 1
  --wait-for "$dir/env" || return 1
  assert_eq "" "$(grep WTCODE_TEST_LEAK "$dir/env")" "sees nothing of the caller's"
}

# --fake-osascript DIR RC -- an osascript that records its args, one per
# line, to DIR/osascript.args and exits with RC, never touching a real app
--fake-osascript() {
  mkdir -p "$1/bin"
  printf '#!/usr/bin/env bash\ncat >/dev/null; shift; printf "%%s\\n" "$@" > %q; exit %d\n' "$1/osascript.args" "$2" > "$1/bin/osascript"
  chmod +x "$1/bin/osascript"
}

test_detached_in_terminal_app_opens_a_window() {
  local dir=$1 out script long
  --fake-osascript "$dir" 0
  mkdir -p "$dir/bin"; --recording-tool "$dir/bin/tool" "$dir/ran"
  out=$(TERM_PROGRAM=Apple_Terminal PATH="$dir/bin:$PATH" "$WTCODE" --detached :term tool "a b" 2>&1) ||
    { echo "  $(red FAIL): $out" >&2; return 1; }
  assert_contains "$out" "new Terminal window" "says where it went" || return 1
  assert_eq "cd $GIT_WORKTREE_ROOT/term && tool 'a b'" "$(<"$dir/osascript.args")" "types the cd and the command, as given" || return 1
  # what fits in characters but not in bytes goes in a script too
  TERM_PROGRAM=Apple_Terminal PATH="$dir/bin:$PATH" "$WTCODE" --detached :term3 tool "$(printf '한%.0s' {1..300})" >/dev/null 2>&1 || return 1
  [[ $(<"$dir/osascript.args") == "cd "*" && . "*/wtcode-launch-*.sh ]] || { echo "  $(red FAIL): 900 bytes of Korean were typed in" >&2; return 1; }
  # too long to type: a script runs it instead, args intact
  long=$(printf 'word %.0s' {1..300})
  TERM_PROGRAM=Apple_Terminal PATH="$dir/bin:$PATH" "$WTCODE" --detached :term2 tool $'two\nlines' "$long" >/dev/null 2>&1 || return 1
  script=$(<"$dir/osascript.args")
  [[ $script == "cd $GIT_WORKTREE_ROOT/term2 && . "*/wtcode-launch-*.sh ]] || { echo "  $(red FAIL): expected a cd and a script to run, got: $script" >&2; return 1; }
  script=${script#*&& . }
  (cd "$GIT_WORKTREE_ROOT/term2" && PATH="$dir/bin:$PATH" bash "$script")
  assert_eq "two
lines|$long|" "$(sed -n '2,$p' "$dir/ran")" "the script runs the command, newlines included" || return 1
}

test_detached_fails_when_terminal_app_does() {
  local dir=$1 out rc=0
  --fake-osascript "$dir" 1
  out=$(TERM_PROGRAM=Apple_Terminal PATH="$dir/bin:$PATH" "$WTCODE" --detached :fail tool 2>&1) || rc=$?
  [[ $rc -ne 0 ]] || { echo "  $(red FAIL): should fail" >&2; return 1; }
  assert_contains "$out" "could not open a new Terminal window" "explains why"
}

###############################################################################
# main
###############################################################################

ALL_TESTS=(
  test_branch_on_different_named_worktree
  test_chaotic_case_branch_wins_over_dir
  test_matching_branch_and_dir_still_works
  test_branch_name_prefix_is_not_a_match
  test_remote_name_finds_drifted_local_branch
  test_trailing_colon_forces_new_branch
  test_leading_colon_still_works
  test_multi_colons_both_sides
  test_only_colons_errors
  test_dir_holding_other_branch_uses_suffix
  test_suffix_skips_occupied_n
  test_after_suffix_resolves_via_precheck
  test_new_branch_default
  test_existing_branch_not_checked_out_anywhere
  test_branch_sharing_a_tag_name_is_not_reset
  test_tag_argument_is_just_a_new_branch_name
  test_head_argument_is_refused
  test_slash_in_new_branch_name
  test_list_scopes
  test_list_orders
  test_unexpected_worktree_dir_shown_and_searchable
  test_name_column_width_follows_terminal
  test_base_labels_and_header
  test_fzf_cycle_and_state
  test_history_and_tool_picker_state
  test_tmux_version_gate
  test_alt_enter_creates_typed_name
  test_picked_tool_is_remembered_even_if_main_picker_is_canceled
  test_split_command
  test_blank_tool_falls_back_to_default
  test_echo_hostile_tool_text_is_kept_verbatim
  test_base_flag_is_not_exported_to_the_tool
  test_explicit_sha_base_is_labeled_as_given
  test_cycling_scope_clears_the_updating_marker
  test_worktree_root_is_compared_canonically
  test_state_untouched_by_noninteractive_runs
  test_base_ref_env_and_flag
  test_provisions_claude_settings_symlinks
  test_provisions_claude_settings_skips_existing_file
  test_provisions_claude_gitignore_when_needed
  test_provisions_claude_gitignore_skipped_when_already_ignored
  test_provisions_claude_settings_safe_with_existing_claude_dir
  test_provisions_claude_settings_idempotent_rerun
  test_no_provisioning_for_non_claude_tools
  test_provisions_trust_flags_in_claude_json
  test_trust_flags_not_overwritten_if_entry_exists
  test_trust_keeps_symlinked_claude_json_and_its_mode
  test_trust_from_parallel_launches_is_not_lost
  test_trust_leaves_an_unparsable_claude_json_alone
  test_trust_gives_up_at_once_in_a_read_only_dir
  test_typed_modes_deliver_a_long_multiline_arg
  test_launch_script_is_kept_for_rerun_and_goes_with_the_worktree
  test_detached_inside_tmux_starts_an_unselected_window
  test_detached_window_survives_the_tool_being_interrupted
  test_tmux_modes_target_the_callers_pane
  test_new_window_opens_right_after_the_callers
  test_detached_split_opens_an_unselected_pane
  test_split_spans_the_window_edge_and_always_fits
  test_detached_split_keeps_a_zoomed_pane_zoomed
  test_split_without_detached_runs_in_the_new_pane
  test_detached_refuses_without_tmux_or_a_known_terminal
  test_detached_keeps_the_callers_env_out
  test_detached_in_terminal_app_opens_a_window
  test_detached_fails_when_terminal_app_does
)

if [[ $# -gt 0 ]]; then
  tests_to_run=("$@")
else
  tests_to_run=("${ALL_TESTS[@]}")
fi

for t in "${tests_to_run[@]}"; do
  run_test "$t"
done

echo
if (( fail == 0 )); then
  echo "$(green "all $pass tests passed")"
else
  echo "$(red "$fail failed"), $pass passed"
  printf '  %s\n' "${failures[@]}"
  exit 1
fi
