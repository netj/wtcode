# wtcode

**Effortlessly launch your favorite code tool in a git worktree.**

*worktree code* / *what-the-code* -- streamlines git worktree selection, creation, and launching tools like [Claude Code](https://claude.ai/code), [lazygit](https://github.com/jesseduffield/lazygit), your editor, or any command.

## Install

### Homebrew

```sh
brew install netj/tap/wtcode
```

### PyPI (via [uv](https://docs.astral.sh/uv/))

```sh
uv tool install wtcode
```

Or try it without installing:

```sh
uvx wtcode
```

> **Note:** `uv tool install` is recommended over `uvx` for regular use.
> `uvx` keeps a parent `uv tool run` process alive, which can interfere with tools like tmux that detect the working directory from the process tree.

### From source

```sh
git clone https://github.com/netj/wtcode.git
ln -s "$PWD/wtcode.sh" /usr/local/bin/wtcode
```

## Usage

```
wtcode [--base REF] [--detached] [--window | --split[=v|h]] [BRANCH] [CMD [CMD-ARGS...]]
wtcode [--base REF] [--detached] [--window | --split[=v|h]] --exec CMD [CMD-ARGS...]
```

- **`BRANCH`** -- Git branch or worktree name. If omitted and [fzf](https://github.com/junegunn/fzf) is available, interactively select one. An existing local branch, or a remote one given as `REMOTE/NAME`, is used as is; any other text is slugified into a new branch name. Tags and commits are not looked up (use `--base REF` to start from one). Surround with `:` to create a new branch (use `:::name` or `name:::` to avoid fzf matching the colons).
- **`CMD`** -- Command to launch in the worktree. Defaults to `$WTCODE_TOOL`, or the first available of: `claude`, `aider`, `codex`, `$SHELL`.
  When `CMD` resolves to plain `claude` (no extra args) in a worktree that already existed, wtcode launches `claude /resume` so it opens straight into your last session there. Press `Esc` in the picker to start a new session instead.
- **`--exec`** -- Skip the branch argument; select interactively via fzf, then launch `CMD`.
- **`--base REF`** -- Fork a brand-new branch from `REF`.
- **`--detached`** -- Start `CMD` in the background and return right away, leaving your current pane/window alone. Useful when a coding agent spins off a sub-task into its own worktree, e.g. `wtcode --detached :fix-x claude "fix x"`. Where the tool goes:
  - inside tmux: a new window right after the current one, not selected (with `--split`, a new pane)
  - in Terminal.app: a new Terminal window, with the window you were in put back in front
  - anywhere else: wtcode refuses to run

  wtcode only sets the working directory: the tool gets the new window's own environment, not the caller's (though tmux does pass on the caller's `PATH`), so a tool that needs particular env vars should set them itself (e.g. a wrapper script). The command is typed into the new window's shell, as `cd WORKTREE && CMD`, so it is in that shell's history, and the window stays open on that shell when the tool exits.
- **`--window`** -- Inside tmux, launch in a new window, right after the current one, and switch to it (same as `WTCODE_TMUX_MODE=new-window`).
- **`--split[=v|h]`** -- Inside tmux, launch in a new pane instead of the current one (same as `WTCODE_TMUX_MODE=split-window`, with `WTCODE_SPLIT=v|h`). It takes half the window: `v` (the default) across its full width at the top, `h` across its full height on the right. Once the window has no room left, it opens a new window instead. With `--detached`, your pane stays selected, and zoomed if it was (or was alone in its window, so nothing on screen changes), e.g. `wtcode --detached --split=h :fix-x claude "fix x"`.
- **`--help`** / **`--version`** -- Show help or version info.

### Examples

```sh
wtcode feature-x                  # launch default tool in feature-x worktree
wtcode feature-x lazygit          # launch lazygit
wtcode feature-x claude --resume  # launch claude with flags
wtcode --exec claude --resume     # select interactively, launch claude --resume
wtcode :new-feature               # create new branch and worktree
wtcode                            # interactive branch selection via fzf
WTCODE_TOOL=cursor wtcode feature  # use cursor as default tool
```

## Environment variables

| Variable | Description |
|---|---|
| `WTCODE_TOOL` | Default tool to launch (e.g., `claude`, `lazygit`, `vim`, `cursor`); `WTCODE_CMD` is a deprecated alias |
| `WTCODE_USE_CURRENT_BRANCH` | When creating a brand-new branch, fork it from the current HEAD instead of the default: `origin/HEAD` (falling back to `origin/main`, then `origin/master`) |
| `WTCODE_BASE_REF` | Fork brand-new branches from this ref (also `wtcode --base REF`) |
| `WTCODE_BRANCH_SCOPE` | Initial picker scope: `all`, `worktree`, `local`, `remote` |
| `WTCODE_BRANCH_ORDER` | Initial picker order: `recent`, `name`, `full` (remote/name) |
| `WTCODE_STATE_FILE` | Where the picker remembers its last state (default `$XDG_STATE_HOME/wtcode/state`; empty disables) |
| `WTCODE_DETACHED` | Set to `true` to always `--detached` |
| `WTCODE_SPLIT` | Where a `split-window` pane goes: `v` (full width, at the top; default) or `h` (full height, on the right) |
| `WTCODE_DEBUG` | Enable debug tracing when set to any value |
| `GIT_WORKTREE_ROOT` | Override the directory where worktrees are created |

## How it works

1. **Select/specify a branch** -- pass as argument or pick interactively with fzf
2. **Create or switch to the worktree** -- worktrees are organized under `$GIT_WORKTREE_ROOT` (defaults to `../<repo>.worktrees/`)
3. **Provision Claude Code, if that's what you're launching** -- when the resolved tool is `claude`, the worktree is auto-trusted (skips the "do you trust this folder" dialog) and `.claude/settings.json` / `.claude/settings.local.json` are symlinked in from the main repo if not already present -- never for other tools, never clobbering a file that's already there
4. **Launch the tool** -- runs the specified command (or smart default) inside the worktree. A command too long or not safe to type into a shell, such as `wtcode foo claude "$(cat brief.md)"`, is saved as a script, `wtcode-launch-<hash>.sh`, named by its content, and that's sourced instead. Scripts are kept in the worktree's git dir (`git rev-parse --git-dir`), so they can be rerun from shell history. A linked worktree's scripts go away with `git worktree remove`; the main checkout's pile up in `.git/` until you delete them

## Dependencies

- **git** -- required
- **[fzf](https://github.com/junegunn/fzf)** -- recommended, for interactive branch selection
- **[jq](https://jqlang.github.io/jq/)** -- optional, for Claude Code auto-trust setup (no dependency needed for the settings symlinking itself)

## License

[MIT](LICENSE)
