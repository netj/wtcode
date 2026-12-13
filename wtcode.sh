#!/usr/bin/env bash
# wtcode -- launch a code tool in a git worktree for a given branch
# https://github.com/netj/wtcode
# Author: Jaeho Shin <netj@sparcs.org>
# Created: 2026-02-03
set -eu
shopt -s extglob

# detect well-known AI coding agents via the env vars they set on their own
# subprocesses -- send-keys/AppleScript fire into whatever pane/tab/window
# happens to be current, which is unsafe to do behind an agent's back while
# it's working (it may be a pane/window the user is watching, or one running
# an unrelated task). exec is always safe: it just replaces the agent's own
# child process.
--running-under-coding-agent() {
  [[ -n ${CLAUDECODE:-} || -n ${CURSOR_AGENT:-} || -n ${GEMINI_CLI:-} ||
     -n ${CODEX_SANDBOX:-} || -n ${CODEX_SANDBOX_NETWORK_DISABLED:-} ]]
}

# declare all WTCODE_* env vars and their defaults in one place
: ${WTCODE_TOOL:=${WTCODE_CMD:-}}   # WTCODE_CMD: deprecated alias
: ${WTCODE_USE_CURRENT_BRANCH:=false}
: ${WTCODE_BASE_REF:=}          # ref to fork new branches from (also: --base REF)
: ${WTCODE_BRANCH_SCOPE:=}      # initial picker scope: all|worktree|local|remote
: ${WTCODE_BRANCH_ORDER:=}      # initial picker order: recent|name|full
# where the picker remembers its last state; set to empty to disable
: ${WTCODE_STATE_FILE=${XDG_STATE_HOME:-$HOME/.local/state}/wtcode/state}
: ${WTCODE_DETACHED:=false}       # start the tool in the background (also: --detached)
: ${WTCODE_SPLIT:=v}              # a split-window pane: v (top, full width) or h (right, full height)
if --running-under-coding-agent; then
  : ${WTCODE_TMUX_MODE:=exec}
  : ${WTCODE_TERMINAL_MODE:=exec}
else
  : ${WTCODE_TMUX_MODE:=send-keys}
  : ${WTCODE_TERMINAL_MODE:=send-keys}
fi
: ${WTCODE_DEBUG:=}

${WTCODE_DEBUG:+set -x}

--msg() { echo "wtcode: $*" >&2; }
# @q ARG... -- the args as POSIX shell words, for typing into any shell or
# writing into a script: plain words stay bare (so an alias still expands),
# anything else is single-quoted by bash's own `alias` printing, which does
# '...' with '\'' the same in bash 3.2 through 5 (unlike set -x, ${a@Q} and
# printf %q, which use $'..' in bash 5). newlines, tabs, $, !, etc. are then
# taken literally by bash, zsh and sh/dash.
@q() {
  local a q out=()
  for a; do
    case $a in
      '')     ;;  # empty: left bare it would vanish, so it must be ''
      =*)     ;;  # leading =: zsh expands bare =foo to foo's path
      *[!A-Za-z0-9_./:@+,=-]*) ;;  # whitespace, quotes, $, !, globs, ~, etc.
      *)      out+=("$a"); continue ;;  # plain word: bare
    esac
    alias q="$a"; q=$(alias q); out+=("${q#*=}")
  done
  unalias q 2>/dev/null
  printf '%s\n' "${out[*]-}"
}
--sanitize-branch-name() {
  printf '%s' "$1" |
    tr '[:upper:]' '[:lower:]' |   # lowercase
    sed 's/[^a-z0-9/_-]/-/g' |     # replace non-alnum to hyphens
    sed 's/--*/-/g' |              # collapse consecutive hyphens
    sed 's|//*|/|g' |              # collapse consecutive slashes
    sed 's|-*/-*|/|g' |            # no hyphens adjacent to slashes
    sed 's|^[-/]*||; s|[-/]*$||'   # trim leading/trailing hyphens/slashes
}

WTCODE_VERSION=0.8.0
--version() { echo "wtcode $WTCODE_VERSION"; }
--help() {
  cat <<USAGE
wtcode $WTCODE_VERSION -- launch a code tool in a git worktree

Usage: wtcode [--base REF] [--detached] [--window | --split[=v|h]] [BRANCH] [CMD [CMD-ARGS...]]
       wtcode [--base REF] [--detached] [--window | --split[=v|h]] --exec CMD [CMD-ARGS...]

  BRANCH     Git branch or worktree name to switch to.
             Any other text is slugified into a new branch name; tags and
             commits are not looked up (use --base REF to start from one).
             If omitted and fzf is available, interactively select one.
             Surround with ':' to force creating a new branch
             (use multiple colons to avoid fzf matching, e.g., :::my-branch
             or my-branch:::).

  CMD        Command to launch in the worktree (default: \$WTCODE_TOOL,
             or first available of: ${WTCODE_TOOLS_TO_TRY[*]}, \$SHELL).

  --exec     Skip branch argument; select interactively, then launch CMD.

  --base REF Fork a brand-new branch from REF (same as \$WTCODE_BASE_REF).

  --detached Start CMD in the background and return right away, leaving the
             current pane/window alone (same as WTCODE_DETACHED=true), e.g. for
             a coding agent spinning off a sub-task into its own worktree.
             Inside tmux, runs in a new window right after the current one,
             without switching to it (with --split, a new pane: see below).
             In Terminal.app (macOS), opens a new window behind the current
             one. Anywhere else, wtcode refuses to run.
             Overrides WTCODE_TMUX_MODE/WTCODE_TERMINAL_MODE, except for
             WTCODE_TMUX_MODE=split-window.

  --window   Inside tmux, launch in a new window, right after the current one,
             and switch to it (same as WTCODE_TMUX_MODE=new-window).

  --split[=v|h]
             Inside tmux, launch in a new pane taking half the window (same as
             WTCODE_TMUX_MODE=split-window WTCODE_SPLIT=v|h): v (default), its
             full width at the top; h, its full height on the right. With
             --detached, the current pane stays selected, and zoomed if it was
             (or was the only one in its window, so nothing on screen changes).

Interactive picker keys (when BRANCH is omitted):
  ctrl-s     scope: all, worktree, local, remote (all and worktree also show and
             match a worktree directory that drifted from its branch name
             or sits outside the main checkout and worktrees root)
  ctrl-o     order: recent, name (remote shown as a suffix), remote/name
  ctrl-r     base for a new branch: the default, the current branch (or
             origin/HEAD, when that differs from the default)
  ctrl-t     tool: nested picker of installed tools and recent commands;
             type a new command/args to launch it (unless CMD was given)
  alt-enter  create a new branch named after what you typed (never the
             highlighted one); plain Enter does that too when nothing matches
  ctrl-l     git remote update, then reload
  Changes made in the picker are remembered for next time, even if canceled.

Environment variables:
  WTCODE_TOOL            Default tool to launch (e.g., claude, lazygit, vim); WTCODE_CMD is a deprecated alias
  WTCODE_USE_CURRENT_BRANCH
                         When creating a brand-new branch, fork it from the
                         current HEAD instead of the default: origin/HEAD
                         (falling back to origin/main, then origin/master)
  WTCODE_BASE_REF        Fork brand-new branches from this ref (overrides the above)
  WTCODE_BRANCH_SCOPE    Initial picker scope (all|worktree|local|remote)
  WTCODE_BRANCH_ORDER    Initial picker order (recent|name|full)
  WTCODE_STATE_FILE      Where the picker remembers its last state
                         (default: \$XDG_STATE_HOME/wtcode/state; empty disables)
  WTCODE_TMUX_MODE       When in tmux, control how the tool is launched:
                           send-keys    - send command to current pane (default in tmux,
                                          unless run by a known AI coding agent -- see below)
                           split-window - create split pane with send-keys (see --split)
                           new-window   - create new window with send-keys (see --window)
                           exec         - exec the tool directly (opt out of send-keys)
  WTCODE_TERMINAL_MODE   Outside tmux, control how the tool is launched:
                           send-keys    - reuse the current tab/window via AppleScript
                                          (default; macOS only, unless run by a known AI
                                          coding agent -- see below). Terminal.app and
                                          Ghostty 1.3+ use their own scripting support;
                                          any other terminal falls back to simulated
                                          keystrokes
                           exec         - exec the tool directly (opt out of send-keys)

                         When wtcode is invoked by a known AI coding agent (detected via
                         CLAUDECODE, CURSOR_AGENT, GEMINI_CLI, CODEX_SANDBOX, or
                         CODEX_SANDBOX_NETWORK_DISABLED), both modes default to exec
                         instead of send-keys, since send-keys/AppleScript would inject
                         keystrokes into a pane/tab/window the agent doesn't control while
                         it's still working. Set the env var explicitly to override.
                         An agent that wants the tool in its own window, without
                         waiting for it, should use --detached instead.
  WTCODE_DETACHED        Set to true to always run --detached
  WTCODE_SPLIT           Where WTCODE_TMUX_MODE=split-window opens its pane:
                           v - across the window's full width, at the top (default)
                           h - across the window's full height, on the right
  WTCODE_DEBUG           Enable debug tracing when set
  GIT_WORKTREE_ROOT      Override the directory where worktrees are created

Examples:
  wtcode feature-x                  # select/create worktree, launch default tool
  wtcode feature-x lazygit          # launch lazygit in the worktree
  wtcode feature-x claude --resume  # launch claude with --resume
  wtcode --exec claude --resume     # select interactively, launch claude --resume
  wtcode :new-feature               # create new branch and worktree
  wtcode --detached :fix-x claude "fix x"  # start claude on a new branch, in the background
  WTCODE_TOOL=cursor wtcode feature  # use cursor as the default tool
USAGE
}

# commands to try as default, in order of preference
WTCODE_TOOLS_TO_TRY=(
    $WTCODE_TOOL
    claude
    aider
    codex
)

###############################################################################
## --default-base-ref -- ref to fork a brand-new branch from
###############################################################################
# defaults to origin/HEAD (falling back to origin/main, then origin/master),
# so new worktrees start from the repo's default branch instead of whatever
# happens to be checked out where wtcode was invoked. set
# WTCODE_USE_CURRENT_BRANCH=true to restore the old behavior of forking from
# the current HEAD. only consults local remote-tracking refs -- never
# touches the network.
--default-base-ref() {
  if [[ -n $WTCODE_BASE_REF ]]; then
    echo "$WTCODE_BASE_REF"
    return
  fi
  if [[ $WTCODE_USE_CURRENT_BRANCH == true ]]; then
    git rev-parse HEAD
    return
  fi
  local ref
  for ref in origin/HEAD origin/main origin/master; do
    git rev-parse --verify -q "$ref" &>/dev/null && { echo "$ref"; return; }
  done
  git rev-parse HEAD
}

###############################################################################
## interactive picker support -- remembered state, key-binding callbacks
###############################################################################
# The fzf picker lets you cycle some options with key bindings:
#   ctrl-s scope   ctrl-o order   ctrl-r base ref   ctrl-l update
#   alt-enter  create a new branch named after what you typed, not the highlighted one
#   ctrl-t tool: opens a nested picker of installed tools and recently
#           launched commands; type anything to launch a new command/args
# The current values live in small files under a temp dir ($1 of the --fzf-*
# callbacks, which fzf runs as separate processes); every change is also saved
# to $WTCODE_STATE_FILE right away, for next time. none of this is touched when
# a BRANCH is given on the command line.

WTCODE_SCOPES=(all worktree local remote)
WTCODE_ORDERS=(recent name full)   # full: sort by remote/name, name: by name alone

--self() {
  local src=${BASH_SOURCE[0]}
  echo "$(cd "$(dirname "$src")" && pwd)/$(basename "$src")"
}

# --state-get KEY -- last remembered value (empty if none)
--state-get() {
  [[ -n $WTCODE_STATE_FILE && -r $WTCODE_STATE_FILE ]] || return 0
  sed -n "s/^$1=//p" "$WTCODE_STATE_FILE" | tail -1
}

# --state-save KEY=VALUE... -- remember values, keeping the other keys
--state-save() {
  [[ -n $WTCODE_STATE_FILE ]] || return 0
  {
    mkdir -p "$(dirname "$WTCODE_STATE_FILE")"
    local tmp=$WTCODE_STATE_FILE.$$ kv
    { [[ -r $WTCODE_STATE_FILE ]] && cat "$WTCODE_STATE_FILE"; true; } > "$tmp"
    for kv; do
      grep -v "^${kv%%=*}=" "$tmp" > "$tmp.2" || true
      printf '%s\n' "$kv" >> "$tmp.2"
      mv "$tmp.2" "$tmp"
    done
    mv "$tmp" "$WTCODE_STATE_FILE"
  } 2>/dev/null || --msg "could not save state to $WTCODE_STATE_FILE"
}

# --pick-valid VALUE DEFAULT CHOICES... -- VALUE if among CHOICES, else DEFAULT
--pick-valid() {
  local v=$1 d=$2 c; shift 2
  for c; do [[ $c == "$v" ]] && { echo "$v"; return; }; done
  echo "$d"
}

# --next-in-cycle CURRENT ITEMS... -- the item after CURRENT, wrapping around
--next-in-cycle() {
  local cur=$1 item take=false; shift
  for item; do
    $take && { echo "$item"; return; }
    [[ $item == "$cur" ]] && take=true
  done
  echo "$1"
}

# --base-ref-for MODE -- the ref a new branch is forked from in each base mode
--base-ref-for() {
  case $1 in
    current) echo HEAD ;;
    origin)  git rev-parse --verify -q origin/HEAD &>/dev/null && echo origin/HEAD || --default-base-ref ;;
    *)       --default-base-ref ;;
  esac
}

# --base-modes -- the distinct bases ^r cycles: default, current branch, and
# origin/HEAD (only when that isn't what default already is)
--base-modes() {
  local def head; def=$(--default-base-ref); head=$(git rev-parse HEAD 2>/dev/null) || head=
  echo default
  [[ $def == "$head" ]] || echo current   # default fell back to HEAD: same thing
  [[ $(--base-ref-for origin) == "$def" ]] || echo origin
}

# --base-label MODE -- "<exact branch> (why)", what a new branch would fork from
--base-label() {
  local ref name
  case $1 in
    current) name=$(git branch --show-current 2>/dev/null); echo "${name:-HEAD} (current)" ;;
    origin)  echo "$(git rev-parse --abbrev-ref origin/HEAD 2>/dev/null || echo origin/HEAD) (origin/HEAD)" ;;
    *)
      ref=$(--default-base-ref)
      if [[ -z $WTCODE_BASE_REF && $ref =~ ^[0-9a-f]{40}$ ]]; then name=$(git branch --show-current 2>/dev/null); name=${name:-HEAD}   # (the fallback to HEAD)
      elif [[ $ref == origin/HEAD ]]; then name=$(git rev-parse --abbrev-ref origin/HEAD 2>/dev/null || echo "$ref")
      else name=$ref
      fi
      echo "$name (default)" ;;
  esac
}

# --split-command STRING -- shell-like words (quotes and backslashes), NUL-separated
--split-command() {
  local s=$1 i=0 c q= word= started=false
  while (( i < ${#s} )); do
    c=${s:i:1}
    if [[ $q == "'" ]]; then
      if [[ $c == "'" ]]; then q=; else word+=$c; fi
    elif [[ $q == '"' ]]; then
      if [[ $c == '"' ]]; then q=
      elif [[ $c == '\' && ${s:i+1:1} == ['"\$`'] ]]; then word+=${s:i+1:1}; i=$((i+1))
      else word+=$c
      fi
    else
      case $c in
        "'"|'"') q=$c; started=true ;;
        '\')     word+=${s:i+1:1}; i=$((i+1)); started=true ;;
        [[:space:]]) if $started; then printf '%s\0' "$word"; word=; started=false; fi ;;
        *)       word+=$c; started=true ;;
      esac
    fi
    i=$((i+1))
  done
  if $started; then printf '%s\0' "$word"; fi
}

# --available-tools -- installed tools worth offering, one per line
--available-tools() {
  local c seen=' '
  for c in ${WTCODE_TOOL:+"$WTCODE_TOOL"} "${WTCODE_TOOLS_TO_TRY[@]}" "${SHELL:-bash}"; do
    [[ -n $c && $seen != *" $c "* ]] || continue
    # an explicit $WTCODE_TOOL is always offered; the rest only if installed
    if [[ $c == "${WTCODE_TOOL-}" ]] || type "$c" &>/dev/null; then
      echo "$c"; seen+="$c "
    fi
  done
}

# --fzf-init -- make the state dir for one picker session, print its path
--fzf-init() {
  local dir v
  dir=$(mktemp -d "${TMPDIR:-/tmp}/wtcode.XXXXXX")
  # env vars/args win over what was remembered
  v=${WTCODE_BRANCH_SCOPE:-$(--state-get scope)}
  --pick-valid "$v" all "${WTCODE_SCOPES[@]}" > "$dir/scope"
  v=${WTCODE_BRANCH_ORDER:-$(--state-get order)}
  --pick-valid "$v" recent "${WTCODE_ORDERS[@]}" > "$dir/order"
  if [[ -n $WTCODE_BASE_REF || $WTCODE_USE_CURRENT_BRANCH == true ]]; then
    echo default > "$dir/base"
  else
    --pick-valid "$(--state-get base)" default $(--base-modes) > "$dir/base"
  fi
  --base-label "$(<"$dir/base")" > "$dir/base_label"
  if [[ -n ${WTCODE_TOOL_FIXED-} ]]; then
    echo "$WTCODE_TOOL_FIXED" > "$dir/tool_fixed"
  else
    # initial: $WTCODE_TOOL, else the last used command if still installed,
    # else the first installed tool
    v=${WTCODE_TOOL:-$(--state-get tool)}
    [[ -n $WTCODE_TOOL ]] || type "${v%% *}" &>/dev/null || v=$(--available-tools | head -1)
    printf '%s\n' "$v" > "$dir/tool"
  fi
  echo "$dir"
}

# --fzf-commit DIR -- apply the final picker state (changes were already saved
# as they were made, so they survive canceling too)
--fzf-commit() {
  local dir=$1 base tool
  base=$(<"$dir/base")
  [[ $base == default ]] || WTCODE_PICKED_BASE=$(--base-ref-for "$base")   # (not WTCODE_BASE_REF: that may be exported to the tool)
  if [[ -r $dir/tool ]]; then
    tool=$(<"$dir/tool")
    WTCODE_PICKED_TOOL=$tool
    --history-add "$tool"
  fi
}

# --fzf-cycle DIR KIND -- advance scope|order|base|tool to its next value
--fzf-cycle() {
  local dir=$1 kind=$2 choices
  case $kind in
    scope) choices=("${WTCODE_SCOPES[@]}") ;;
    order) choices=("${WTCODE_ORDERS[@]}") ;;
    base)  choices=($(--base-modes)) ;;
  esac
  --next-in-cycle "$(<"$dir/$kind")" "${choices[@]}" > "$dir/$kind.new"
  mv "$dir/$kind.new" "$dir/$kind"
  # a scope/order reload cancels an update in flight, so its marker must go
  [[ $kind == base ]] || rm -f "$dir/updating"
  --state-save "$kind=$(<"$dir/$kind")"   # remembered right away, even if the picker is canceled
  [[ $kind == base ]] && --base-label "$(<"$dir/base")" > "$dir/base_label"
  return 0
}

# recently launched commands, most recent first
--history-file() { [[ -n $WTCODE_STATE_FILE ]] && echo "$WTCODE_STATE_FILE.cmds" || true; }
--history-add() {
  local f; f=$(--history-file); [[ -n $f && -n $1 ]] || return 0
  { { printf '%s\n' "$1"; grep -vxF -- "$1" "$f" 2>/dev/null || true; } | head -20 > "$f.new" && mv "$f.new" "$f"; } 2>/dev/null || true
}

# --fzf-pick-tool DIR -- nested picker for the tool (run via ctrl-t)
# lists recent commands and installed tools; typing text that matches nothing
# (or pressing alt-enter) takes the typed text as-is, e.g. `claude --resume`
--fzf-pick-tool() {
  local dir=$1 f out query key choice prompt='tool> '
  [[ -e $dir/in_popup ]] || prompt='wtcode tool> '
  f=$(--history-file)
  out=$(
    { [[ -n $f && -r $f ]] && cat "$f"; --available-tools; } | awk '!seen[$0]++' |
    fzf --print-query --expect alt-enter --prompt "$prompt" --height 100% --layout reverse \
        --header 'Pick a tool/recent command, or type a new command with args.
enter: pick highlighted (or typed text if nothing matches)   alt-enter: use typed text as-is' ||
    true
  )
  # fzf prints just the query when nothing matches, else query, key, choice
  { read -r query || true; read -r key || true; read -r choice || true; } <<< "$out"
  if [[ $key == alt-enter || -z $choice ]]; then choice=$query; fi
  choice=${choice#"${choice%%[![:space:]]*}"} choice=${choice%"${choice##*[![:space:]]}"}   # trim
  if [[ -n $choice ]]; then
    printf '%s\n' "$choice" > "$dir/tool"
    # remembered right away: it's a deliberate choice that should survive
    # canceling the main picker
    --state-save tool="$choice"
    --history-add "$choice"
  fi
  return 0
}

# --tmux-at-least MAJOR MINOR -- is the running tmux at least this version?
--tmux-at-least() {
  local v; v=$(tmux -V 2>/dev/null) || return 1
  [[ $v =~ ([0-9]+)\.([0-9]+) ]] || return 1
  (( BASH_REMATCH[1] > $1 || (BASH_REMATCH[1] == $1 && BASH_REMATCH[2] >= $2) ))
}

# --fzf-pick DIR -- run the picker, print fzf's output (query, then selection).
# inside tmux, fzf's own --tmux is NOT used: since tmux 3.7/fzf 0.7x it opens
# a floating *pane*, whose keys go through tmux's key tables, so the prefix
# (e.g. OPTMUX's C-t) and root bindings (bind -n) get swallowed before fzf
# sees them. a display-popup overlay hands every key to the program instead.
--fzf-pick() {
  local dir=$1
  if [[ -n ${TMUX:-} ]] && type tmux &>/dev/null && --tmux-at-least 3 3; then
    local self cmd envs=() v
    self=$(--self)
    # started marks that the popup really ran: if it was then dismissed (Esc on
    # the popup, client detached, ...) that's a cancel, NOT a reason to fall
    # back to showing a second, different picker
    printf -v cmd ': > %q; %q %q --fzf-run %q > %q' "$dir/started" "$BASH" "$self" "$dir" "$dir/out"
    : > "$dir/in_popup"
    # a popup doesn't inherit our environment; pass along what matters
    # (not exported, but the key-binding callbacks need them)
    envs+=(-e "WTCODE_BASE_REF=$WTCODE_BASE_REF" -e "WTCODE_USE_CURRENT_BRANCH=$WTCODE_USE_CURRENT_BRANCH")
    for v in $(compgen -e); do
      [[ $v =~ ^(PATH|HOME|SHELL|USER|LOGNAME|TMPDIR|LANG|LC_[A-Z]+|XDG_[A-Z_]+|WTCODE_[A-Z_]+|GIT_[A-Z_]+|FZF_[A-Z_]+)$ ]] &&
        envs+=(-e "$v=${!v}")
    done
    tmux display-popup -E ${TMUX_PANE:+-t "$TMUX_PANE"} -d "$PWD" -w 90% -h 70% -b rounded \
         -T ' wtcode ' ${envs[@]+"${envs[@]}"} "$cmd" 2>/dev/null || true
    if [[ -e $dir/started ]]; then
      cat "$dir/out" 2>/dev/null || true   # (empty when dismissed or canceled)
      return 0
    fi
    rm -f "$dir/in_popup"   # no client to show a popup on, etc.: fall back
  fi
  --fzf-run "$dir"
}

# --fzf-run DIR -- the picker itself (also what runs inside the tmux popup)
--fzf-run() {
  local dir=$1 self b dir_q
  { set +x; } &>/dev/null
  self=$(--self)
  printf -v b '%q %q' "$BASH" "$self"   # command prefix for the key bindings
  printf -v dir_q '%q' "$dir"
  local opts=() prompt='branch> '
  # a popup is titled ' wtcode '; anywhere else the prompt says what this is
  [[ -e $dir/in_popup ]] || { opts+=(--tmux 90%,70%); prompt="wtcode $prompt"; }
  if [[ ! -e $dir/tool_fixed ]]; then
    opts+=(--bind "ctrl-t:execute($b --fzf-pick-tool $dir_q)+transform-header($b --fzf-header $dir_q)")
  fi
  --list-branches "$(<"$dir/scope")" "$(<"$dir/order")" |
  WTCODE_BASE_REF=$WTCODE_BASE_REF WTCODE_USE_CURRENT_BRANCH=$WTCODE_USE_CURRENT_BRANCH \
  fzf --ansi --color --print-query --delimiter=$'\t' --with-nth=2 --nth=1 \
      --preview "$b --fzf-preview {1} {3}" \
      --preview-window 'right,50%,wrap,<120(down,40%,wrap)' \
      --header "$(--fzf-header "$dir")" \
      --bind "ctrl-s:execute-silent($b --fzf-cycle $dir_q scope)+reload($b --fzf-list $dir_q)" \
      --bind "ctrl-o:execute-silent($b --fzf-cycle $dir_q order)+reload($b --fzf-list $dir_q)" \
      --bind "ctrl-r:execute-silent($b --fzf-cycle $dir_q base)+transform-header($b --fzf-header $dir_q)" \
      --bind "ctrl-l:execute-silent(: > $dir_q/updating)+transform-header($b --fzf-header $dir_q)+reload($b --fzf-update $dir_q)" \
      --bind "alt-enter:execute-silent(: > $dir_q/force_new)+accept" \
      --bind "load:transform-header($b --fzf-header $dir_q)" \
      ${opts[@]+"${opts[@]}"} \
      --prompt "$prompt" || true
}

# --fzf-preview BRANCH [LINE] -- preview pane: the picker's one-line summary,
# then what BRANCH has relative to the base new branches fork from
# (git diff --stat BASE...BRANCH, plus the commits that are only on BRANCH)
--fzf-preview() {
  local branch=${1-} line=${2-} base b=$'\e[1m' r=$'\e[0m'
  [[ -z $line ]] || printf '%s\n\n' "$line"
  [[ -n $branch ]] || return 0
  base=$(--default-base-ref 2>/dev/null) || return 0
  if [[ $branch == "$base" ]] || ! git rev-parse --verify -q "$branch^{commit}" &>/dev/null; then
    return 0
  fi
  printf '%s%s...%s%s\n' "$b" "${base:0:40}" "$branch" "$r"
  git log --oneline --no-decorate --color=never -n 10 "$base..$branch" 2>/dev/null
  echo
  git -c color.ui=always diff --stat=${FZF_PREVIEW_COLUMNS:-80} "$base...$branch" 2>/dev/null
}

--fzf-list() { --list-branches "$(<"$1/scope")" "$(<"$1/order")"; }

--fzf-update() {
  GIT_TERMINAL_PROMPT=0 git remote update </dev/null &>/dev/null || true
  rm -f "$1/updating"   # (the header, in place, goes back on the next result)
  --fzf-list "$1"
}

# --fzf-header DIR -- the current values are bold (fzf --ansi styles headers)
--fzf-header() {
  local dir=$1 scope order tool update b=$'\e[1m' r=$'\e[0m'
  case $(<"$dir/scope") in
    worktree) scope=worktrees ;;
    *)        scope="$(<"$dir/scope") branches" ;;   # all/local/remote branches
  esac
  case $(<"$dir/order") in full) order=remote/name ;; *) order=$(<"$dir/order") ;; esac
  if [[ -r $dir/tool_fixed ]]; then tool="tool: $b$(<"$dir/tool_fixed")$r (given)"; else tool="^t tool: $b$(<"$dir/tool")$r"; fi
  update='^l update remotes'
  [[ ! -e $dir/updating ]] || update="^l ${b}updating remotes...$r"   # inline: the rest of the header stays
  echo "Enter: select, or create if nothing matches   $tool"
  echo "alt-enter: create new worktree   ^r branch from: $b$(<"$dir/base_label")$r"
  echo "^s scope: $b$scope$r   ^o order: $b$order$r   $update"
}

# --list-width -- columns the picker's list gets, for sizing the name column.
# Inside fzf (reload) $FZF_COLUMNS is the whole terminal; the initial listing
# runs before fzf starts, so ask the terminal. The preview takes the right half
# at 120+ columns (see --fzf-run's --preview-window), else it goes below.
--list-width() {
  local cols=${FZF_COLUMNS:-0}
  (( cols > 0 )) || cols=$(stty size 2>/dev/null </dev/tty | cut -d' ' -f2)
  [[ $cols == [0-9]* ]] || cols=${COLUMNS:-0}
  (( cols >= 120 )) && cols=$(( cols / 2 - 2 ))
  echo "$cols"
}

# --list-branches [SCOPE] [ORDER] -- candidates for the picker
# format: branch_name<TAB>indicator branch_name<TAB>date hash [upstream] subject
--list-branches() {
  local scope=${1:-all} order=${2:-recent}
  { set +x; } &>/dev/null
  # NOTE: git branch --format uses ref-filter syntax which doesn't support
  # pretty-format's %<(N,trunc) truncation. Using bash to handle truncation,
  # alignment, and coloring instead.
  local local_branches sort_args   # (colors: dim gray 2;90m is for the remote/ part and worktree paths)
  local_branches=$(git branch --format='%(refname:lstrip=2)')
  # the two places worktrees are expected: the main checkout, and the root
  # where wtcode puts the rest (see --enter-git-worktree)
  local main_wt wt_root=${GIT_WORKTREE_ROOT:-}
  main_wt=$(cd "$(git rev-parse --git-common-dir)/.." 2>/dev/null && pwd -P) || main_wt=
  [[ -z $wt_root && -z $main_wt ]] || : ${wt_root:=$main_wt.worktrees}
  # compare like with like: git reports canonical paths (no symlinks, no trailing /)
  [[ ! -d $wt_root ]] || wt_root=$(cd "$wt_root" && pwd -P)
  case $order in
    name) sort_args=(-k3,3f -k1,1n) ;;   # by name alone; local before remote on ties
    full) sort_args=(-k4,4f) ;;          # by remote/name
    *)    sort_args=(-k1,1n -k2,2nr) ;;  # local first, then remote, each by recency
  esac
  {
    # stage 1: isremote epoch namekey, then the x-prefixed fields (x keeps
    # read from collapsing empty tab-separated ones)
    if [[ $scope == all || $scope == local || $scope == worktree ]]; then
      git branch --format=$'%(committerdate:unix)\tx%(refname:lstrip=2)\tx%(HEAD)\tx%(worktreepath)\tx%(committerdate:relative)\tx%(objectname:short)\tx%(upstream:track)\tx%(contents:subject)' |
      awk -F'\t' -v OFS='\t' -v scope="$scope" '
        scope == "worktree" && $3 != "x*" && $4 == "x" { next }
        { print 0, $1, $2, $2, $3, $4, $5, $6, $7, $8 }'
    fi
    # remote-tracking branches that don't have a local counterpart
    if [[ $scope == all || $scope == remote ]]; then
      git branch -r --format=$'%(committerdate:unix)\tx%(refname:lstrip=2)\tx>\tx\tx%(committerdate:relative)\tx%(objectname:short)\tx\tx%(contents:subject)' |
      WTCODE_LOCALS=$local_branches awk -F'\t' -v OFS='\t' '
        BEGIN { n = split(ENVIRON["WTCODE_LOCALS"], a, "\n"); for (i = 1; i <= n; i++) have[a[i]] = 1 }
        { ref = substr($2, 2) }
        ref ~ /\/HEAD$/ { next }
        { name = ref; sub(/^[^\/]*\//, "", name) }
        name in have { next }
        { print 1, $1, "x" name, "x" ref, $3, $4, $5, $6, $7, $8 }'
    fi
  } |
  sort -t $'\t' "${sort_args[@]}" |
  cut -f4- |
  WTCODE_SCOPE=$scope WTCODE_ORDER=$order WTCODE_MAIN_WT=$main_wt WTCODE_WT_ROOT=$wt_root \
  WTCODE_COLS=$(--list-width) \
  awk -F'\t' '
    function sx(f) { return substr(f, 2) }   # strip the x prefix
    BEGIN {
      scope = ENVIRON["WTCODE_SCOPE"]; order = ENVIRON["WTCODE_ORDER"]
      main_wt = ENVIRON["WTCODE_MAIN_WT"]; wt_root = ENVIRON["WTCODE_WT_ROOT"]; home = ENVIRON["HOME"]
      reset = "\033[0m"; green = "\033[32m"; cyan = "\033[36m"; blue = "\033[34m"; yellow = "\033[33m"
      muted = "\033[2;90m"; red = "\033[31m"
      # the name column grows with the terminal width so a worktree'"'"'s full
      # dir name fits when there is space; the name keeps at least 20 chars
      colw = ENVIRON["WTCODE_COLS"] - 6   # the pane less marker, indicator, scrollbar
      if (ENVIRON["WTCODE_COLS"] + 0 <= 0) colw = 50   # width unknown
      if (colw < 30) colw = 30
    }
    {
      branch = sx($1); head = sx($2); worktree = sx($3); date = sx($4); hash = sx($5)
      upstream = sx($6); subject = sx($7)
      pre = ""; suf = ""; nm = branch
      # indicator and color: HEAD (*) takes precedence, then worktree (+)
      if (head == "*") { ind = "*"; c = green }
      else if (worktree != "") { ind = "+"; c = cyan }
      else if (head == ">") {
        # remote-only: mute the remote part, as a prefix (remote/name) or,
        # when sorting by name alone, as a suffix: name (remote)
        ind = " "; c = reset
        i = index(branch, "/"); rem = substr(branch, 1, i - 1); nm = substr(branch, i + 1)
        if (order == "name") suf = " (" rem ")"; else pre = rem "/"
      } else { ind = " "; c = reset }
      # worktrees also show where they are, searchable too, when that is
      # unexpected: under the root but drifted from the branch name (wtcode puts
      # branch X at <root>/X), or somewhere else entirely. the main checkout and
      # in-place worktrees show nothing. local/remote scopes are about branches
      if (worktree != "" && worktree != main_wt && (scope == "all" || scope == "worktree")) {
        rel = worktree
        if (wt_root != "" && index(worktree, wt_root "/") == 1) rel = substr(worktree, length(wt_root) + 2)
        else if (home != "" && index(worktree, home "/") == 1) rel = "~/" substr(worktree, length(home) + 2)
        if (rel != branch) suf = " @ " rel
      }
      # truncate to fit, then pad (before adding colors)
      room = colw - length(pre) - length(suf); if (room < 20) room = 20
      if (length(suf) > colw - 20) { suf = " @ .." substr(suf, length(suf) - (colw - 25) + 1); room = 20 }
      if (length(nm) > room) nm = substr(nm, 1, room - 2) ".."
      padw = colw - length(pre) - length(nm) - length(suf)
      pad = padw > 0 ? sprintf("%" padw "s", "") : ""
      date = sprintf("%14s", date)
      if (upstream != "") upstream = red upstream reset " "
      printf "%s\t%s %s%s%s%s%s%s\t%s%s%s  %s%s%s %s%s\n", branch, ind, \
        muted, pre, reset, c nm reset, muted suf reset, pad, \
        blue, date, reset, yellow, hash, reset, upstream, subject
    }'
}

# whether exactly this ref exists. unlike rev-parse, never resolves a revision
# (tag, commit, HEAD~1) or, on macOS, a name that differs only in case
--ref-exists() { git for-each-ref --format='%(refname)' "$1" | grep -qxF "$1"; }

###############################################################################
## --enter-git-worktree -- select branch and create/switch worktree
###############################################################################
--enter-git-worktree() {
  local branch_name=
  WTCODE_WORKTREE_EXISTED=false

  # 1. determine which branch/worktree to use
  if [[ $# -gt 0 ]]; then
    branch_name=$1; shift
  elif type fzf &>/dev/null; then
    # if branch name unspecified, use fzf to select one or enter a new name.
    # key bindings cycle scope/order/base/tool, see --fzf-* below
    local fzf_dir
    fzf_dir=$(--fzf-init)
    # fzf prints the typed query, then the selection (if any)
    local picked
    picked=$(--fzf-pick "$fzf_dir")
    if [[ -e $fzf_dir/force_new ]]; then
      # alt-enter: the typed text is a new name, never an existing ref
      branch_name=$(head -1 <<< "$picked")
      [[ -n $branch_name ]] && branch_name=:$branch_name
    else
      branch_name=$(cut -f1 <<< "$picked" | tail -1)
    fi
    [[ -z ${branch_name-} ]] || --fzf-commit "$fzf_dir"
    rm -rf "$fzf_dir"
  else  # abort if fzf not available
    branch_name=${1:?Need a worktree/branch name as first argument}; shift
  fi

  if [[ -z ${branch_name-} ]]; then
    --msg "no branch selected"
    exit 1
  fi

  # leading or trailing ':' forces new branch creation
  # multiple colons (e.g., :::my-branch or my-branch:::) help avoid fzf matching
  local force_new_branch=false
  if [[ $branch_name == :* || $branch_name == *: ]]; then
    force_new_branch=true
    branch_name=${branch_name##+(:)}
    branch_name=${branch_name%%+(:)}
    : ${branch_name:?non-empty branch name required around ':'}
  fi

  # sanitize free-form text into a valid git branch name
  # (an existing local or remote branch is taken as is)
  if $force_new_branch ||
     ! { --ref-exists "refs/heads/$branch_name" || --ref-exists "refs/remotes/$branch_name"; }; then
    branch_name=$(--sanitize-branch-name "$branch_name")
    : ${branch_name:?branch name is empty after sanitization}
  fi

  # check if branch_name refers to a remote branch (e.g., origin/feature-x)
  local remote_branch=
  if ! $force_new_branch; then
    for remote in $(git remote); do
      if [[ $branch_name == "$remote/"* ]]; then
        remote_branch=$branch_name
        branch_name=${branch_name#"$remote/"}
        break
      fi
    done
  fi

  # a new branch "head" makes HEAD ambiguous on case-insensitive filesystems
  if [[ $branch_name == head ]] && ! --ref-exists refs/heads/head; then
    --msg "not creating a branch named 'head'"
    exit 1
  fi

  # if the branch is already checked out on a worktree, use that worktree
  # regardless of its directory name — avoids "already checked out" failures
  # when branches and worktree directories have drifted apart (e.g., after
  # something like claude ran `git checkout` inside a worktree)
  if ! $force_new_branch; then
    local existing_worktree
    # (the pattern also matches branches under $branch_name/, so compare names)
    existing_worktree=$(git for-each-ref --format='%(refname) %(worktreepath)' "refs/heads/$branch_name" 2>/dev/null |
      awk -v ref="refs/heads/$branch_name" '$1 == ref {print substr($0, length(ref) + 2)}')
    if [[ -n $existing_worktree ]]; then
      --msg "branch '$branch_name' is checked out at: $existing_worktree"
      cd "$existing_worktree"
      WTCODE_WORKTREE_EXISTED=true
      return 0
    fi
  fi

  # 2. create or switch to the worktree
  cd "$(git rev-parse --show-toplevel)"
  : ${GIT_WORKTREE_ROOT:=$(
    git_common_dir=$(git rev-parse --git-common-dir)
    cd "$git_common_dir"
    cd ..
    repo_name=$(basename "$PWD")
    echo "$PWD"/../"$repo_name".worktrees
  )}

  local worktree_path="$GIT_WORKTREE_ROOT"/"$branch_name"

  # if the default worktree directory exists but holds a different branch
  # (e.g., something like claude swapped branches with `git checkout`), pick
  # a fresh numbered suffix instead of stealing it. branch-is-checked-out
  # case is already handled above, so we only need to check the default path.
  if [[ -e "$worktree_path"/.git ]]; then
    local existing_branch
    existing_branch=$(git -C "$worktree_path" branch --show-current 2>/dev/null)
    if [[ -n $existing_branch && $existing_branch != "$branch_name" ]]; then
      --msg "$worktree_path holds branch '$existing_branch'; picking a new path for '$branch_name'"
      local n=2
      while [[ -e "$GIT_WORKTREE_ROOT/$branch_name-$n" ]]; do
        n=$((n+1))
      done
      worktree_path="$GIT_WORKTREE_ROOT/$branch_name-$n"
    fi
  fi

  if [[ -e "$worktree_path"/.git ]]; then
    --msg "using existing worktree: $worktree_path"
    WTCODE_WORKTREE_EXISTED=true
  elif [[ -n ${remote_branch-} ]] && ! --ref-exists "refs/heads/$branch_name"; then
    # remote branch: create local tracking branch in a new worktree
    --msg "creating worktree for remote branch: $remote_branch"
    git worktree add -b "$branch_name" "$worktree_path" "$remote_branch"
    git -C "$worktree_path" branch --set-upstream-to="$remote_branch" "$branch_name"
  elif --ref-exists "refs/heads/$branch_name"; then
    # branch exists, just check it out in a new worktree with the same name
    --msg "creating worktree for branch: $branch_name"
    git worktree add "$worktree_path" "$branch_name"
  else
    # fork a base ref and create the new worktree: defaults to origin/HEAD
    # (falling back to origin/main, origin/master, then the current HEAD);
    # set WTCODE_USE_CURRENT_BRANCH=true to always fork from the current
    # branch instead
    local base_ref
    base_ref=${WTCODE_PICKED_BASE:-$(--default-base-ref)}
    --msg "creating worktree with new branch: $branch_name (from $base_ref)"
    git worktree add -b "$branch_name" "$worktree_path" "$base_ref"
  fi
  cd "$worktree_path"

  # ensure the branch is checked out on the worktree
  [[ $(git branch --show-current) = $branch_name ]] ||
    git checkout "$branch_name" --
}

###############################################################################
## --trust-claude-project -- add a worktree to Claude Code's ~/.claude.json
###############################################################################
# --trust-claude-project DIR -- mark DIR as trusted in ~/.claude.json, unless it
# has an entry there already. Newer Claude Code versions also gate a separate
# "pre-approves N tool permissions" onboarding screen (shown when
# .claude/settings.local.json grants auto-approve rules) that
# hasTrustDialogAccepted alone doesn't suppress -- hasCompletedProjectOnboarding
# is needed too.
#
# The new content is renamed into place, so no one reads a half-written file. It
# is written over a `cp -p` of the original to keep its mode, next to wherever a
# symlinked ~/.claude.json points, so the link stays a link.
#
# wtcode instances take turns (mkdir is the lock; macOS has no flock), so that
# parallel launches don't drop each other's entries. Still unprotected: claude
# doesn't take this lock, so what it writes between our read and our rename is
# lost.
--trust-claude-project() (   # (a subshell, for its variables and trap)
  export worktree_path=$1
  file=$HOME/.claude.json
  while [[ -L $file ]]; do
    link=$(readlink "$file")
    [[ $link == /* ]] || link=$(dirname "$file")/$link
    file=$link
  done
  has_entry='.projects[env.worktree_path]'
  if jq -e "$has_entry" "$file" &>/dev/null; then return 0; fi

  # (else every mkdir fails below, as if the lock were held)
  if [[ ! -w $(dirname "$file") ]]; then
    --msg "not pre-trusting this worktree for claude: cannot write next to $file"
    return 0
  fi

  lock=$file.wtcode.lock tries=0
  until mkdir "$lock" 2>/dev/null; do
    if (( ++tries > 100 )); then   # ~10s
      --msg "not pre-trusting this worktree for claude: could not lock $lock (remove it if no other wtcode is running)"
      return 0
    fi
    sleep 0.1
  done
  tmp=$file.wtcode.tmp
  trap 'rm -f "$tmp"; rmdir "$lock"' EXIT

  if jq -e "$has_entry" "$file" &>/dev/null; then return 0; fi   # added meanwhile
  # -s: jq succeeds with no output on an empty file, e.g. one being rewritten
  cp -p "$file" "$tmp" &&
    jq '.projects[env.worktree_path] = {hasTrustDialogAccepted: true, hasCompletedProjectOnboarding: true}' \
      "$file" >"$tmp" &&
    [[ -s $tmp ]] &&
    mv -f "$tmp" "$file" ||
    --msg "not pre-trusting this worktree for claude: could not update $file"
)

###############################################################################
## --provision-claude-settings -- Claude Code setup, only when launching claude
###############################################################################
# Everything Claude-Code-specific lives here so it runs once, synchronously,
# before dispatch -- regardless of tmux mode -- and only when the resolved
# tool is actually `claude`. See the call site in --launch-code-tool.
--provision-claude-settings() {
  # auto-trust this worktree in Claude Code's global config
  if type jq &>/dev/null && [[ -f ~/.claude.json ]]; then
    --trust-claude-project "$PWD"
  fi

  # symlink project-local settings from the main worktree, if not already
  # present here -- never clobber a file that's git-tracked, hook-provisioned,
  # or already customized in this worktree (including from a prior run: a
  # dangling/previously-created symlink also counts as "already present").
  local main_root
  main_root=$(
    git_common_dir=$(git rev-parse --git-common-dir)
    cd "$git_common_dir"
    cd ..
    pwd
  )
  [[ -d "$main_root/.claude" ]] || return 0   # nothing to provision from
  [[ "$main_root" == "$PWD" ]] && return 0    # already in the main worktree

  local name created_names=()
  for name in settings.json settings.local.json; do
    local src="$main_root/.claude/$name" dst="$PWD/.claude/$name"
    [[ -e "$src" ]] || continue                 # nothing to link
    [[ -e "$dst" || -L "$dst" ]] && continue    # don't clobber existing/broken link
    mkdir -p "$PWD/.claude"                     # safe no-op if .claude/ (with other content) already exists
    ln -s "$src" "$dst"
    --msg "symlinked .claude/$name from main worktree"
    created_names+=("$name")
  done

  (( ${#created_names[@]} > 0 )) || return 0

  local gi="$PWD/.claude/.gitignore"
  [[ -e $gi ]] && return 0   # respect a pre-existing, possibly customized file

  local already_ignored=true
  for name in "${created_names[@]}"; do
    git check-ignore -q ".claude/$name" || already_ignored=false
  done
  $already_ignored && return 0

  {
    echo '# wtcode: symlinked from the main worktree; never commit these here'
    echo 'settings.json'
    echo 'settings.local.json'
  } >"$gi"
  --msg "created .claude/.gitignore"
}

###############################################################################
## --typeable-command -- a command line that survives being typed into a shell
###############################################################################
# Typing is how a command gets into a shell's history, but it only works for
# plain, short ones: until the shell is back at its prompt (wtcode itself is
# still running in it, or it's just starting) the tty buffers the input, and
# drops what exceeds MAX_CANON (1024 bytes on macOS); a tmux command can't
# exceed ~16KB; and shells act on a typed tab, newline, or !word. So a command
# like `claude "$(cat brief.md)"` goes into a script, and sourcing that is
# typed instead: it runs in the same shell, aliases and all, as if typed.

# --launch-script LINE... -- save these lines as a script, print its path.
# it's kept, so the command can be rerun from history, or looked into; in the
# worktree's own git dir, so it's invisible to git and removed along with the
# worktree (an untracked file would get committed, or block the removal)
--launch-script() {
  local script tmp
  script=$(git rev-parse --absolute-git-dir) || return 1
  # named by a hash of its content: the same command reuses its script, so
  # history holds one line per command (12 digits: different ones won't collide
  # even after years of them piling up in the main checkout's .git)
  script+=/wtcode-launch-$(printf '%s\n' "$@" | git hash-object --stdin | cut -c1-12).sh
  # written aside, then moved in: a shell still reading the old one (bash reads
  # scripts as it goes) or sourcing it right now never sees a half-written file
  tmp=$(mktemp "$script.XXXXXX") || return 1   # (mktemp makes it 0600)
  # (no #! line: it's only ever sourced, or run with an explicit $BASH)
  printf '%s\n' "$@" > "$tmp" && mv -f "$tmp" "$script" || { rm -f "$tmp"; return 1; }
  echo "$script"
}

# --typeable-command CMD... -- CMD quoted, or a line sourcing a script of it
--typeable-command() {
  local cmd script
  cmd=$(@q "$@")
  # (bytes, not characters, with the `cd` to the worktree typed before it)
  if [[ "$*" == *[[:cntrl:]]* ]] || (( $(printf 'cd %s && %s\n' "$(@q "$PWD")" "$cmd" | wc -c) > 900 )); then
    script=$(--launch-script "$cmd") || return 1
    cmd=". $(@q "$script")"
  fi
  printf '%s\n' "$cmd"
}

###############################################################################
## --terminal-send-keys -- tmux-like send-keys for GUI terminal apps
###############################################################################
# Reuses the current tab/window in the surrounding terminal app, outside
# tmux. cd_cmd/run_cmd are sent as two separate lines rather than one
# `cd X && cmd` line, since the shell's PROMPT_COMMAND (what updates the
# tab/window title via OSC 7/6) only fires between commands, at the next
# prompt -- a single `&&` line never shows one, so the title would stay
# stale for as long as cmd runs.
#
# macOS-only: dispatches on $TERM_PROGRAM by looking for a matching
# --terminal-send-keys--macos--$TERM_PROGRAM function -- add support for
# another terminal app by just defining one, named to match its
# $TERM_PROGRAM value exactly. `type osascript` fails (and this returns 1)
# on any other platform, so this whole mechanism is a no-op there and
# callers just fall back to exec. Also returns 1 if there's no terminal
# emulator signal (TERM_PROGRAM/TERMINAL_EMULATOR, as in ~/.zprofile) at all.
--terminal-send-keys() {
  local worktree_path="$PWD"
  local cd_cmd="cd $(@q "$worktree_path")" run_cmd

  # TODO: support Linux/general-unix terminals (and SSH sessions) too --
  # e.g. terminals with OSC 7/6 + a way to inject text (wezterm cli,
  # kitty @ send-text, iterm2's escape sequences, etc). For now this whole
  # mechanism is macOS-only and returns 1 (falls back to exec) elsewhere.
  type osascript &>/dev/null || return 1

  local termprog=${TERM_PROGRAM-${TERMINAL_EMULATOR-}}
  [[ -n $termprog ]] || return 1
  run_cmd=$(--typeable-command "$@") || return 1
  if type -- "--terminal-send-keys--macos--$termprog" &>/dev/null; then
    "--terminal-send-keys--macos--$termprog" "$cd_cmd" "$run_cmd"
  else
    --terminal-send-keys--macos--system-events "$cd_cmd" "$run_cmd"
  fi
}

# `do script ... in front window`: reuses Terminal's front window via a real
# Apple Event, not a keystroke. `osascript -` reads the script from stdin;
# without it, osascript treats argv[0] as a script *file* path.
--terminal-send-keys--macos--Apple_Terminal() {
  local result
  result=$(osascript - "$@" <<'APPLESCRIPT'
on run argv
  tell application "Terminal"
    try
      repeat with line_cmd in argv
        do script (line_cmd as text) in front window
      end repeat
      set frontmost of front window to true
      return "OK"
    on error
      return "NOTFOUND"
    end try
  end tell
end run
APPLESCRIPT
  ) || return 1
  [[ $result == OK ]]
}

# Ghostty 1.3+ ships a real AppleScript dictionary: `input text ... to
# term` targets the terminal focused in the front window's selected tab.
# Falls back to --macos--system-events since this is still a young feature.
--terminal-send-keys--macos--ghostty() {
  local result rc
  result=$(osascript - "$@" <<'APPLESCRIPT'
on run argv
  tell application "Ghostty"
    try
      set term to focused terminal of selected tab of front window
      repeat with line_cmd in argv
        input text ((line_cmd as text) & "\n") to term
      end repeat
      return "OK"
    on error
      return "NOTFOUND"
    end try
  end tell
end run
APPLESCRIPT
  ); rc=$?
  [[ $rc -eq 0 && $result == OK ]] || --terminal-send-keys--macos--system-events "$@"
}

# Last resort: fake keystrokes via System Events (needs Accessibility
# permission). No `activate` call -- $TERM_PROGRAM isn't always a real app
# name, so this relies on the calling terminal still being frontmost.
--terminal-send-keys--macos--system-events() {
  local result
  result=$(osascript - "$@" <<'APPLESCRIPT'
on run argv
  tell application "System Events"
    try
      repeat with line_cmd in argv
        keystroke (line_cmd as text)
        key code 36 -- Return
        delay 0.05
      end repeat
      return "OK"
    on error
      return "NOTFOUND"
    end try
  end tell
end run
APPLESCRIPT
  ) || return 1
  [[ $result == OK ]]
}

###############################################################################
## --launch-detached -- start the tool out of sight, without taking focus
###############################################################################
# For spinning off parallel work, e.g. a coding agent starting a sub-task in
# its own worktree: the tool gets a window (or pane) of its own, nothing
# current is typed into or selected, and wtcode returns right away. Only
# inside tmux (see --tmux-launch) or Terminal.app; anywhere else wtcode
# refuses (starting a tmux server of its own would hand the caller's env to
# every window that server ever opens).

# fail before picking or creating a worktree, if --detached can't work here
--check-detached() {
  [[ $WTCODE_DETACHED == true ]] || return 0
  [[ -n ${TMUX:-} || ${TERM_PROGRAM-} == Apple_Terminal ]] && return 0
  --msg "--detached only works inside tmux or Terminal.app"
  exit 1
}

# `do script` opens a new window and types the command into its shell, and
# Terminal brings it to the front, so the window that was in front is put back
# on top after
--launch-detached--Apple_Terminal() {
  local cmd
  cmd=$(--typeable-command "$@") || exit
  osascript - "cd $(@q "$PWD") && $cmd" >/dev/null <<'APPLESCRIPT' ||
on run argv
  tell application "Terminal"
    set prev to missing value
    if (count of windows) > 0 then set prev to front window
    do script (item 1 of argv)
    if prev is not missing value then set frontmost of prev to true
  end tell
end run
APPLESCRIPT
    { --msg "could not open a new Terminal window"; exit 1; }
  --msg "started in the background, in a new Terminal window"
}

###############################################################################
## --tmux-launch -- type the command into the caller's pane, or a new one
###############################################################################
# Typed, as `cd WORKTREE && CMD`, so it lands in that shell's history, and
# the shell is still there when the tool exits. Where it's typed, by
# WTCODE_TMUX_MODE: the caller's pane (send-keys), a new pane (split-window)
# or window (new-window), right after the caller's. With --detached, a new pane or window that isn't
# selected: a window unless split-window. Everything is targeted from the
# caller's pane: left to itself, tmux picks the active pane of the session's
# current window, which may be one the user is working in.
#
# A new pane is split across the window's whole edge (split-window -f) and
# takes half of it, at the top (WTCODE_SPLIT=v, like optmux's -) or on the
# right (h, like tmux-pain-control's \): splitting the caller's pane alone
# would keep shrinking it, until tmux has no space for a new pane. When even
# that no longer fits, a new window it is.
--tmux-launch() {
  local mode=$WTCODE_TMUX_MODE d= cmd pane=${TMUX_PANE-} window out side zoom= kind
  if [[ $WTCODE_DETACHED == true ]]; then
    d=-d
    [[ $mode == split-window ]] || mode=new-window
  fi
  cmd=$(--typeable-command "$@") || exit
  cmd="cd $(@q "$PWD") && $cmd"
  local fmt='#{session_name}:#{window_index} #{pane_id}'
  if [[ $mode == split-window ]]; then
    case $WTCODE_SPLIT in
      h) side=(-h) ;;
      v) side=(-v -b) ;;   # above, so the caller's pane keeps its bottom edge
      *) --msg "unknown WTCODE_SPLIT: $WTCODE_SPLIT (expected: v, h); using v"; side=(-v -b) ;;
    esac
    # a split unzooms the window, or halves a lone pane. when detached, keep
    # what the caller sees as it was, as optmux does: -Z zooms on the caller's
    # pane, if it was zoomed or alone (-Z zooms a window either way)
    [[ -z $d || $(tmux display -p ${pane:+-t "$pane"} '#{||:#{window_zoomed_flag},#{==:#{window_panes},1}}') != 1 ]] || zoom=-Z
    if out=$(tmux split-window $d $zoom -f "${side[@]}" ${pane:+-t "$pane"} -c "$PWD" -P -F "$fmt" 2>&1); then
      kind=pane
    elif [[ $out == *"no space"* ]]; then
      --msg "no room for a new pane in this window, so a new window instead"
      mode=new-window
    else
      --msg "$out"
      exit 1
    fi
  fi
  if [[ $mode == new-window ]]; then
    # (with the session: a window can be linked into more than one)
    window=$(tmux display -p ${pane:+-t "$pane"} '#{session_id}:#{window_id}') &&
    out=$(tmux new-window -a $d -t "$window" -c "$PWD" -n "$(basename "$PWD")" -P -F "$fmt") || exit
    kind=window
  fi
  [[ -z ${out-} ]] || pane=${out##* }
  tmux send-keys ${pane:+-t "$pane"} "$cmd" Enter
  [[ -z $d ]] || --msg "started in the background, in tmux $kind $out"
}

###############################################################################
## --launch-code-tool -- resolve and exec the tool in the worktree
###############################################################################
--launch-code-tool() {
  # resolve the command to launch if not specified
  if [[ $# -eq 0 && -n ${WTCODE_PICKED_TOOL-} ]]; then
    # chosen in the interactive picker; may carry args, e.g. `claude --resume`
    local _w _words=()
    while IFS= read -r -d '' _w; do _words+=("$_w"); done < <(--split-command "$WTCODE_PICKED_TOOL")
    [[ ${#_words[@]} -eq 0 ]] || set -- "${_words[@]}"
  fi
  if [[ $# -eq 0 ]]; then
    for _cmd in "${WTCODE_TOOLS_TO_TRY[@]}"; do
      [[ -n "$_cmd" ]] && type "$_cmd" &>/dev/null && set -- "$_cmd" && break
    done
    # fall back to an interactive shell
    [[ $# -gt 0 ]] || set -- "${SHELL:-bash}"
  fi

  # default to resuming the last session when relaunching claude in a
  # worktree that already existed; press Esc in the picker to start fresh
  # instead. only kicks in when no CMD-ARGS were given, so explicit flags
  # (e.g. `claude --resume`) are never overridden.
  if [[ $1 == claude && $# -eq 1 && ${WTCODE_WORKTREE_EXISTED:-false} == true ]]; then
    set -- "$1" /resume
  fi

  [[ $1 == claude ]] && --provision-claude-settings

  --msg "launching: $*"

  if [[ $WTCODE_DETACHED == true ]]; then
    if [[ -n ${TMUX:-} ]]; then
      --tmux-launch "$@"
    else
      --launch-detached--Apple_Terminal "$@"
    fi
    return 0
  fi

  # when inside tmux, default to send-keys for command history access
  # set WTCODE_TMUX_MODE=exec to opt out and exec directly
  if [[ -n ${TMUX:-} ]] && type tmux &>/dev/null; then
    case $WTCODE_TMUX_MODE in
      send-keys|split-window|new-window)
        --tmux-launch "$@"
        return 0
        ;;
      exec)
        # explicitly opt out of send-keys, fall through to exec
        ;;
      *)
        --msg "unknown WTCODE_TMUX_MODE: $WTCODE_TMUX_MODE (expected: send-keys, split-window, new-window, exec)"
        ;;
    esac
  fi

  # outside tmux: reuse the current tab/window if the terminal app supports
  # it (see --terminal-send-keys). set WTCODE_TERMINAL_MODE=exec to opt out
  if [[ -z ${TMUX:-} ]]; then
    local mode=$WTCODE_TERMINAL_MODE
    case $mode in
      send-keys)
        if --terminal-send-keys "$@"; then
          return 0
        fi
        --msg "could not reuse the current tab/window; falling back to exec"
        ;;
      exec)
        # explicitly opt out of send-keys, fall through to exec
        ;;
      *)
        --msg "unknown WTCODE_TERMINAL_MODE: $mode (expected: send-keys, exec)"
        ;;
    esac
  fi

  # outside tmux, WTCODE_TMUX_MODE=exec, unsupported terminal, or unknown mode: exec directly
  exec "$@"
}

###############################################################################
## main
###############################################################################

-h() { --help "$@"; }

--exec() {
  --check-detached
  [[ $# -gt 0 ]] && WTCODE_TOOL_FIXED=$1   # CMD given: the picker can't change it
  --enter-git-worktree
  --launch-code-tool "$@"
}

--() {
  --check-detached
  if [[ $# -gt 0 ]]; then
    --enter-git-worktree "$1"; shift
  else
    --enter-git-worktree
  fi
  --launch-code-tool "$@"
}

# global options (before BRANCH/CMD): --base REF, --detached, --window, --split[=v|h]
while [[ ${1-} == --base || ${1-} == --base=* || ${1-} == --detached || ${1-} == --window || ${1-} == --split || ${1-} == --split=* ]]; do
  case $1 in
    --base=*) WTCODE_BASE_REF=${1#--base=}; shift ;;
    --base)   WTCODE_BASE_REF=${2:?--base needs a ref}; shift 2 ;;
    --detached) WTCODE_DETACHED=true; shift ;;
    --window)   WTCODE_TMUX_MODE=new-window; shift ;;
    --split)    WTCODE_TMUX_MODE=split-window; shift ;;
    --split=v|--split=h) WTCODE_TMUX_MODE=split-window WTCODE_SPLIT=${1#--split=}; shift ;;
    --split=*)  --msg "${1%%=*} takes v or h, not: ${1#*=}"; exit 1 ;;
  esac
done

# dispatch $1 as a function when it starts with -
[[ ${1-} == -* ]] || set -- -- "$@"
"$@"
