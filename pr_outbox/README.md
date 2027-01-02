# pr_outbox

Queue GitHub pull requests now, send them later.

Prepare PR drafts for local branches while offline, on a weekend, or at 2am. Send them all at once, or one by one, during business hours. Preparing a draft never touches the network.

## Usage

```bash
pr_outbox [COMMAND] [OPTIONS] [DRAFT]
```

With no command, `pr_outbox` lists the queued drafts. Every command accepts `-h` / `--help`.

## Commands

- `add [BRANCH]`: Create or update the draft for `BRANCH` (default: current) and print its path
- `list`: List queued drafts (`-q` for ids only). This is the default command
- `show [DRAFT]`: Print a draft (`--stat` appends a diffstat of the queued commits, like `git show --stat`)
- `diff [DRAFT]`: Diff the queued commits against the base, like the PR's Files tab. Args after the draft (or `--`) pass through to `git diff` (e.g. `pr_outbox diff --stat`)
- `path [DRAFT]`: Print the path of a draft
- `edit [DRAFT]`: Open a draft in the git editor (`GIT_EDITOR`, `core.editor`, `VISUAL`, `EDITOR`)
- `drop [DRAFT...]`: Delete drafts. If one name is wrong, nothing is deleted
- `send [DRAFT...]`: Push the branch and open the PR for each draft

`DRAFT` is a draft id (see `list`), a draft path, or a branch name in the current repository. It defaults to the current branch. With no `DRAFT` and no draft for the current branch, commands offer an `fzf` picker over the outbox (needs `fzf` and a terminal).

## Options

`add`:

- `-t, --title TITLE`: PR title (default: first commit subject since base)
- `-F, --body-file FILE`: Read the PR body from `FILE` (`-` for stdin)
- `-b, --base BRANCH`: Base branch (default: `origin/HEAD`, `main`, or `master`; a [fork](#forks) tries `upstream/HEAD` first)
- `-r, --remote REMOTE`: Remote to push to (default: `origin`)
- `-d, --draft` / `--ready`: Open the PR as a draft, or as ready for review (default)
- `--at TIME`: [Schedule](#scheduled-sends) the draft: `"YYYY-MM-DD HH:MM"` (local time) or `now`
- `--no-at`: Remove the schedule
- `-e, --edit`: Open the draft in the git editor after writing it

`add` refuses the base branch and a branch with no commits ahead of the base.

`send`:

- `-a, --all`: Send every queued draft, scheduled or not
- `--due`: Send [scheduled](#scheduled-sends) drafts whose time has passed
- `-i, --interactive`: Ask before each draft (`y`, `N`, or `q` to stop)
- `-n, --dry-run`: Show what would happen, change nothing
- `-f, --force`: Send outside business hours

## Forks

With `origin` = your fork and `upstream` = the original repository, `send` pushes to `origin` and opens the PR in `upstream`:

```bash
gh pr create --repo github.com/sweet/syrup --head stack:pancake/flip --base main
```

- A fork is a repository with an `upstream` remote on the same host as the push remote, for a different repository. SSH and HTTPS URLs work.
- `add`, `diff` and `send` compare against `upstream/<base>`, so a stale `main` on the fork does not matter. Run `git fetch upstream` to keep it current.
- Without an `upstream` remote, or with `-r upstream`, `send` opens the PR in the repository it pushes to.
- When a push to `origin` fails and you have no write access, `send` forks the repository (or reuses your fork), renames `origin` to `upstream`, adds the fork as `origin`, and opens the PR from there. Only a clone without an `upstream` remote changes.
- `gh` does not support forks owned by an organization ([cli/cli#10093](https://github.com/cli/cli/issues/10093)).

## Business hours

`send` refuses to run outside business hours, so a late-night session does not ping reviewers. The drafts stay queued. `--dry-run` and `--force` skip the check. `list` shows whether the window is open now.

- `PR_OUTBOX_HOURS`: local hours, end excluded (default: `09-18`)
- `PR_OUTBOX_DAYS`: ISO weekdays, `1`=Monday ... `7`=Sunday (default: `1-5`)

## Scheduled sends

Scheduling is opt-in, per draft:

```bash
pr_outbox add --at "2027-01-04 09:00"   # not before Monday 09:00
pr_outbox add --at now                  # next time the window is open
pr_outbox add --no-at                   # back to manual
```

Nothing runs in the background. `send --due` does the sending, when you (or something of yours) run it:

```bash
pr_outbox send --due
```

- The time means "not before". A missed draft goes out on the next run.
- Outside business hours, and when nothing is due, it prints nothing and exits 0.
- A due draft with an empty body is skipped.
- A draft without `send_at` is never sent by `--due`.

`list` shows `[scheduled ...]` or `[due since ...]`. The time is the `send_at:` header field, which is absent on unscheduled drafts.

## Drafts

All drafts live in one global outbox, `${XDG_DATA_HOME:-~/.local/share}/pr_outbox/` (override with `PR_OUTBOX_DIR`). One `send --all` covers every repository. Drafts from any worktree of a repository map to its main checkout.

A draft is a markdown file: a small header, then the PR body.

```markdown
---
repo: /Users/stack/src/github.com/sweet/syrup
branch: pancake/flip
commit: c0ffee5a1ad0f00dfeedfacecafebabedeadbeef
base: main
remote: origin
draft: false
title: flip: add maple syrup
---

## Why

Pancakes need syrup.

## Verification

Ate one.
```

Edit it by hand, or let an LLM agent fill it in. One `add` call sets the title and the body. `add` prints the path on stdout (messages go to stderr), so an agent can also write the body straight into the file later.

```bash
pr_outbox add -t "flip: add maple syrup" -F - <<'MD'
## Why

Pancakes need syrup.

## Verification

Ate one.
MD
```

Quote the heredoc delimiter (`<<'MD'`), so the shell keeps backticks and `$` as is.

Running `add` again updates the draft. Flags you pass replace their fields; the rest stays.

## Snapshots

`add` records the branch tip in `commit:` and pins it with a hidden ref, `refs/pr_outbox/<branch>`, in the shared git dir. The draft does not need the branch after that:

- `git branch -D` the branch: `send` still pushes the snapshot (`<commit>:refs/heads/<branch>`).
- Remove the worktree (`wt remove`, `git worktree remove`): same, because the ref lives in the main repository.
- `git gc --prune=now`: the ref keeps the commits alive.

New commits on the branch after `add` are not sent. `send` refuses that draft (`list` shows `[branch moved, run add to refresh]`), so the PR never carries commits the description does not cover. Run `add` again to move the snapshot to the new tip.

`send` and `drop` delete the ref.

After a successful send, the draft moves to `sent/` with the PR URL and the send time. If `git push` or `gh pr create` fails, the draft stays queued.

## Examples

```bash
# Saturday night: queue two branches, then clean up
pr_outbox add -t "flip: add maple syrup" -F body.md
pr_outbox add waffle/grid -d
git branch -D pancake/flip    # the draft keeps its snapshot

# See what is queued
% pr_outbox
● sweet__syrup__pancake~flip
    pancake/flip @ c0ffee5 → main  [branch deleted, snapshot kept]
    flip: add maple syrup
● sweet__syrup__waffle~grid
    waffle/grid @ f1a7cak → main  [draft]  [no body]
    waffle: square holes

2 drafts queued. Outside business hours (Mon-Fri 09:00-18:00): 'send' needs --force.

# Inspect the queued changes, then rehearse, then send them all
pr_outbox diff pancake/flip --stat
pr_outbox send -n --all
pr_outbox send --all

# Or one at a time
pr_outbox send -i --all
```

## Prerequisites

- `git`
- `gh`, authenticated (only for `send`)
- `fzf` (optional, for picking a draft interactively)
