#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit 2> /dev/null || true

usage() {
    local cmd
    cmd=$(basename "$0")
    cat << EOF
Usage: $cmd [COMMAND] [OPTIONS] [DRAFT]

Queue GitHub pull requests now, send them later.

Prepare PR drafts for local branches while offline or outside business
hours. Send them all at once, or one by one, when it is a good time.
Preparing a draft never touches the network.

A draft can be scheduled with 'add --at'. Nothing runs in the background:
'send --due' sends the scheduled drafts whose time has passed.

Drafts live in one global outbox, so a single 'send --all' covers every
repository. A draft is a markdown file: a small header (repo, branch, commit,
base, remote, draft, title, send_at) between '---' lines, then the PR body. Edit it by
hand, or let an agent write it: 'add' prints its path.

'add' snapshots the branch tip and pins it under refs/pr_outbox/, so the
draft survives 'git branch -D' and worktree removal. Run 'add' again to
refresh the snapshot. 'send' refuses a draft whose branch moved since then.

In a fork, the PR goes to the parent repository. A fork has an 'upstream'
remote for a different repository than the push remote. 'send' opens the PR
there, and the base is compared against 'upstream'. 'gh' does not support
forks owned by an organization.

Without write access to 'origin', 'send' forks the repository. The fork
becomes 'origin' and the original repository becomes 'upstream'.

COMMANDS:
    add [BRANCH]     Create or update the draft for BRANCH (default: current)
                     and print its path
    list             List queued drafts (default command)
    show [DRAFT]     Print a draft ('--stat' appends a diffstat of the
                     queued commits, like 'git show --stat')
    diff [DRAFT]     Diff the queued commits against the base, like the
                     PR's Files tab. Args after the draft (or '--') pass
                     through to 'git diff'
    path [DRAFT]     Print the path of a draft
    edit [DRAFT]     Open a draft in the git editor
    drop [DRAFT...]  Delete drafts
    send [DRAFT...]  Push the branch and open the PR for each draft

    DRAFT is a draft id (see 'list'), a draft path, or a branch name in
    the current repository. It defaults to the current branch. With no
    DRAFT and no draft for the current branch, commands offer an fzf
    picker over the outbox (needs fzf and a terminal).

ADD OPTIONS:
    -t, --title TITLE     PR title (default: first commit subject since base)
    -F, --body-file FILE  Read the PR body from FILE ('-' for stdin)
    -b, --base BRANCH     Base branch (default: origin/HEAD, main, or master;
                          a fork tries upstream/HEAD first)
    -r, --remote REMOTE   Remote to push to (default: origin)
    -d, --draft           Open the PR as a draft
        --ready           Open the PR as ready for review (default)
        --at TIME         Schedule for 'send --due': "YYYY-MM-DD HH:MM"
                          (local time) or 'now'
        --no-at           Remove the schedule
    -e, --edit            Open the draft in the editor after writing it

LIST OPTIONS:
    -q, --quiet           Print draft ids only

SHOW OPTIONS:
    --stat                Append a diffstat of the queued commits

SEND OPTIONS:
    -a, --all             Send every queued draft, scheduled or not
        --due             Send scheduled drafts whose time has passed. Skips
                          drafts with an empty body. Does nothing outside
                          business hours
    -i, --interactive     Ask before each draft
    -n, --dry-run         Show what would happen, change nothing
    -f, --force           Send outside business hours

GLOBAL OPTIONS:
    -h, --help            Show this help message and exit

ENVIRONMENT:
    PR_OUTBOX_DIR         Outbox location
                          (default: \${XDG_DATA_HOME:-~/.local/share}/pr_outbox)
    PR_OUTBOX_HOURS       Business hours, local time, end excluded
                          (default: 09-18, which is 09:00-18:00)
    PR_OUTBOX_DAYS        Business days, 1=Monday ... 7=Sunday
                          (default: 1-5, which is Mon-Fri)

PREREQUISITES:
    - 'git' must be installed
    - 'gh' must be installed and authenticated (only for 'send')
    - 'fzf' is optional, for picking a draft interactively

AGENTS:
    One 'add' call queues a branch with its title and body. No network.
    Stdout is the draft path only; messages go to stderr.

        $cmd add -t "flip: add maple syrup" -F - <<'MD'
        ## Why

        Pancakes need syrup.
        MD

    Quote the heredoc delimiter, so the shell keeps backticks and \$ as is.
    Run 'add' again to revise: only the fields you pass change.

EXAMPLES:
    $cmd                                  See what is queued
    $cmd add                              Queue the current branch
    $cmd add -e                           Queue it and write the body now
    $cmd add -t "Add maple syrup" -F -    Queue it, body from stdin
    $cmd add pancake/flip -b develop -d   Queue another branch as a draft PR
    $cmd send -n --all                    Rehearse sending everything
    $cmd send --all                       Send everything
    $cmd add --at "2027-01-04 09:00"      Schedule for Monday morning
    $cmd send --due                       Send what is due
    $cmd send -i --all                    Send one by one, with a prompt
    $cmd send pancake/flip                Send one draft, by branch name

EXIT CODES:
    0    Success
    1    Error, or at least one draft failed to send
    2    Usage error
EOF
}

die() {
    echo "Error: $*" >&2
    exit 1
}

usage_error() {
    echo "Error: $*" >&2
    echo "Run '$(basename "$0") --help' for usage." >&2
    exit 2
}

need_value() {
    [[ $2 -ge 2 ]] || usage_error "$1 needs a value"
}

check_dependencies() {
    local dep
    for dep in "$@"; do
        command -v "$dep" &> /dev/null || die "Missing required dependency: $dep"
    done
}

outbox_dir() {
    echo "${PR_OUTBOX_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/pr_outbox}"
}

# Main checkout of the current repository, so that all worktrees of one repo
# share their drafts.
repo_root() {
    local common
    common=$(git rev-parse --path-format=absolute --git-common-dir 2> /dev/null) \
        || die "Not inside a git repository"
    if [[ $(basename "$common") == ".git" ]]; then
        dirname "$common"
    else
        echo "$common"
    fi
}

current_branch() {
    git symbolic-ref --quiet --short HEAD 2> /dev/null \
        || die "HEAD is detached; name the branch explicitly"
}

# owner__name from the origin URL, else the directory name.
repo_slug() {
    local url rest
    url=$(git -C "$1" remote get-url origin 2> /dev/null || true)
    if [[ -z $url ]]; then
        basename "$1"
        return
    fi
    url=${url%/}
    url=${url%.git}
    rest=${url%/*}
    echo "${rest##*[/:]}__${url##*/}"
}

# '~' is not valid in git ref names, so it cannot collide with a branch.
draft_id() {
    echo "$(repo_slug "$1")__${2//\//\~}"
}

# Prints "<host> <owner>/<repo>" for an SSH or HTTPS remote URL, nothing for a
# local path.
parse_remote_url() {
    local url=${1%/}
    url=${url%.git}
    if [[ $url =~ ^[a-z+]+://([^/@]*@)?([^/:]+)(:[0-9]+)?/([^/]+/[^/]+)$ ]]; then
        echo "${BASH_REMATCH[2]} ${BASH_REMATCH[4]}"
    elif [[ $url =~ ^([^/@]*@)?([^/:]+):/?([^/]+/[^/]+)$ ]]; then
        echo "${BASH_REMATCH[2]} ${BASH_REMATCH[3]}"
    fi
}

# In a fork, prints "<host>/<owner>/<repo> <fork owner>": the parent for
# 'gh --repo' and the owner for 'gh --head'. Reads only the local config.
fork_info() {
    local repo=$1 remote=$2 url host path parent_host parent_path
    [[ $remote != "upstream" ]] || return 0
    url=$(git -C "$repo" remote get-url --push "$remote" 2> /dev/null) || return 0
    read -r host path <<< "$(parse_remote_url "$url")"
    url=$(git -C "$repo" remote get-url upstream 2> /dev/null) || return 0
    read -r parent_host parent_path <<< "$(parse_remote_url "$url")"
    [[ -n $path && $host == "$parent_host" && $path != "$parent_path" ]] || return 0
    echo "$parent_host/$parent_path ${path%%/*}"
}

# Forks the repository of origin when the account cannot push to it: the fork
# becomes 'origin', the original 'upstream'. Fails when it did not fork.
fork_on_denied() {
    local repo=$1 remote=$2 url host path fork
    [[ $remote == "origin" ]] || return 1
    ! git -C "$repo" remote get-url upstream &> /dev/null || return 1
    url=$(git -C "$repo" remote get-url "$remote" 2> /dev/null) || return 1
    read -r host path <<< "$(parse_remote_url "$url")"
    [[ -n $path ]] || return 1
    # A failed push alone can be a hook or the network, so ask GitHub.
    [[ $(gh api --hostname "$host" "repos/$path" --jq .permissions.push) == "false" ]] || return 1

    echo "    ! No write access to $path, forking it"
    # GitHub answers with the existing fork when there is one.
    fork=$(gh api --hostname "$host" --method POST "repos/$path/forks" --jq .full_name) || return 1
    git -C "$repo" remote rename origin upstream || return 1
    git -C "$repo" remote add origin "${url/"$path"/$fork}" || return 1
    echo "    ! origin is now $fork, upstream is $path"
}

# Sets GH_ARGS, the 'gh' arguments that open the PR.
set_gh_args() {
    local repo=$1 remote=$2 branch=$3 base=$4 title=$5 draft=$6
    local parent owner head=$branch
    read -r parent owner <<< "$(fork_info "$repo" "$remote")"
    [[ -z $parent ]] || head="$owner:$branch"
    GH_ARGS=(pr create --head "$head" --base "$base" --title "$title")
    [[ -z $parent ]] || GH_ARGS+=(--repo "$parent")
    [[ $draft != "true" ]] || GH_ARGS+=(--draft)
}

default_base() {
    local repo=$1 remote=$2 ref name b
    local heads=(origin)
    [[ -z $(fork_info "$repo" "$remote") ]] || heads=(upstream origin)
    for name in "${heads[@]}"; do
        ref=$(git -C "$repo" symbolic-ref --quiet --short "refs/remotes/$name/HEAD" 2> /dev/null || true)
        if [[ -n $ref ]]; then
            echo "${ref#*/}"
            return
        fi
    done
    for b in main master; do
        if git -C "$repo" show-ref --verify --quiet "refs/heads/$b"; then
            echo "$b"
            return
        fi
    done
    echo "main"
}

# Same editor as git commit: GIT_EDITOR, core.editor, VISUAL, EDITOR, vi.
# Run through sh, like git, so values such as 'code --wait' work.
open_editor() {
    local editor
    editor=$(git var GIT_EDITOR 2> /dev/null || echo "${VISUAL:-${EDITOR:-vi}}")
    sh -c "$editor \"\$@\"" "$editor" "$1"
}

snapshot_ref() {
    echo "refs/pr_outbox/$1"
}

# Prints "missing" (repo), "deleted", "moved", or nothing when the branch
# still matches.
branch_state() {
    local repo=$1 branch=$2 commit=$3 tip
    if [[ ! -d $repo ]]; then
        echo "missing"
    elif ! tip=$(git -C "$repo" rev-parse --verify --quiet "refs/heads/$branch" 2> /dev/null); then
        echo "deleted"
    elif [[ $tip != "$commit" ]]; then
        echo "moved"
    fi
}

# The ref to compare against: the base on 'upstream' in a fork, else on the
# push remote, else the local branch. Prints nothing when none exists.
find_base_ref() {
    local repo=$1 base=$2 remote=$3 ref
    local refs=("refs/remotes/$remote/$base" "refs/heads/$base")
    [[ -z $(fork_info "$repo" "$remote") ]] || refs=("refs/remotes/upstream/$base" "${refs[@]}")
    for ref in "${refs[@]}"; do
        if git -C "$repo" rev-parse --verify --quiet "$ref" > /dev/null; then
            ref=${ref#refs/remotes/}
            echo "${ref#refs/heads/}"
            return
        fi
    done
}

default_title() {
    local repo=$1 range=$2 subjects
    [[ -n $range ]] || return 0
    subjects=$(git -C "$repo" log --reverse --format=%s "$range" 2> /dev/null || true)
    echo "${subjects%%$'\n'*}"
}

get_field() {
    awk -v key="$2" '
        NR == 1 { if ($0 != "---") exit; next }
        $0 == "---" { exit }
        {
            i = index($0, ":")
            if (i && substr($0, 1, i - 1) == key) {
                v = substr($0, i + 1)
                sub(/^[ \t]+/, "", v)
                print v
                exit
            }
        }' "$1"
}

# Everything after the closing '---', without leading blank lines.
get_body() {
    awk 'f == 2 { print; next } $0 == "---" { f++ }' "$1" | sed '/./,$!d'
}

# Prints "due", "later", "invalid", or nothing for an unscheduled draft.
schedule_state() {
    local at=$1 now
    [[ -n $at ]] || return 0
    if [[ ! $at =~ ^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])\ ([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
        echo "invalid"
        return
    fi
    now=$(date '+%Y-%m-%d %H:%M')
    if [[ $at > $now ]]; then
        echo "later"
    else
        echo "due"
    fi
}

write_draft() {
    local file=$1 repo=$2 branch=$3 commit=$4 base=$5 remote=$6 draft=$7 title=$8 body_file=$9
    local send_at=${10}
    {
        echo "---"
        echo "repo: $repo"
        echo "branch: $branch"
        echo "commit: $commit"
        echo "base: $base"
        echo "remote: $remote"
        echo "draft: $draft"
        echo "title: $title"
        [[ -z $send_at ]] || echo "send_at: $send_at"
        echo "---"
        echo
        cat "$body_file"
    } > "$file"
}

# True when an interactive draft picker can run.
can_pick() {
    [[ -t 0 ]] && command -v fzf > /dev/null
}

# Prints the path of the draft the user picks. Exits quietly on cancel.
pick_draft() {
    local dir id
    dir=$(outbox_dir)
    shopt -s nullglob
    local files=("$dir"/*.md)
    shopt -u nullglob
    [[ ${#files[@]} -gt 0 ]] || die "Outbox is empty. Queue a branch with '$(basename "$0") add'."
    id=$(printf '%s\n' "${files[@]##*/}" | sed 's/\.md$//' \
        | fzf --prompt="draft> " --preview "'$0' show {}") \
        || exit $?
    echo "$dir/$id.md"
}

resolve_draft() {
    local arg=${1:-} dir repo branch file
    dir=$(outbox_dir)
    if [[ -n $arg && -f "$dir/$arg.md" ]]; then
        echo "$dir/$arg.md"
        return
    fi
    if [[ -n $arg && $arg == *.md && -f $arg ]]; then
        echo "$arg"
        return
    fi
    if [[ -z $arg ]]; then
        if repo=$(repo_root 2> /dev/null); then
            branch=$(current_branch)
            file="$dir/$(draft_id "$repo" "$branch").md"
            if [[ -f $file ]]; then
                echo "$file"
                return
            fi
            can_pick || die "No draft for '$branch' in $repo. Queue it with '$(basename "$0") add $branch', or name a draft id from '$(basename "$0") list'."
        else
            can_pick || die "Not inside a git repository. Name a draft id from '$(basename "$0") list'."
        fi
        pick_draft
        return
    fi
    if ! repo=$(repo_root 2> /dev/null); then
        die "Not inside a git repository. Name a draft id from '$(basename "$0") list'."
    fi
    file="$dir/$(draft_id "$repo" "$arg").md"
    [[ -f $file ]] || die "No draft for '$arg' in $repo. Queue it with '$(basename "$0") add $arg'."
    echo "$file"
}

cmd_add() {
    local branch="" base="" title="" body_src="" remote="" draft="" send_at=""
    local set_title=0 set_body=0 set_at=0 edit=0
    local positional=()

    while [[ $# -gt 0 ]]; do
        case $1 in
            -t | --title) need_value "$1" $#; title=$2; set_title=1; shift 2 ;;
            -F | --body-file) need_value "$1" $#; body_src=$2; set_body=1; shift 2 ;;
            -b | --base) need_value "$1" $#; base=$2; shift 2 ;;
            -r | --remote) need_value "$1" $#; remote=$2; shift 2 ;;
            -d | --draft) draft=true; shift ;;
            --ready) draft=false; shift ;;
            --at) need_value "$1" $#; [[ -n $2 ]] || usage_error "--at needs a value"; send_at=$2; set_at=1; shift 2 ;;
            --no-at) send_at=""; set_at=1; shift ;;
            -e | --edit) edit=1; shift ;;
            -h | --help) usage; exit 0 ;;
            --) shift; positional+=("$@"); break ;;
            -*) usage_error "Unknown option for add: $1" ;;
            *) positional+=("$1"); shift ;;
        esac
    done
    [[ ${#positional[@]} -le 1 ]] || usage_error "add takes one branch, got: ${positional[*]}"
    branch=${positional[0]:-}

    if [[ $send_at == "now" ]]; then
        send_at=$(date '+%Y-%m-%d %H:%M')
    elif [[ -n $send_at && $(schedule_state "$send_at") == "invalid" ]]; then
        usage_error "--at must be 'YYYY-MM-DD HH:MM' or 'now', got '$send_at'"
    fi

    local repo dir id file
    repo=$(repo_root)
    if [[ -z $branch ]]; then
        branch=$(current_branch)
    fi
    [[ $title != *$'\n'* ]] || die "Title must be a single line"

    dir=$(outbox_dir)
    mkdir -p "$dir"
    id=$(draft_id "$repo" "$branch")
    file="$dir/$id.md"

    # The branch tip becomes the snapshot. Without the branch, an existing
    # draft keeps its snapshot, so its title and body stay editable.
    local commit
    if ! commit=$(git -C "$repo" rev-parse --verify --quiet "refs/heads/$branch" 2> /dev/null); then
        [[ -f $file ]] || die "No local branch '$branch' in $repo"
        commit=$(get_field "$file" commit)
    fi

    local body_tmp
    body_tmp=$(mktemp)
    # shellcheck disable=SC2064 # expand now: the variable is local
    trap "rm -f '$body_tmp'" EXIT

    if [[ $set_body -eq 1 ]]; then
        if [[ $body_src == "-" ]]; then
            cat > "$body_tmp"
        else
            [[ -f $body_src ]] || die "No such file: $body_src"
            cat "$body_src" > "$body_tmp"
        fi
    elif [[ -f $file ]]; then
        get_body "$file" > "$body_tmp"
    fi

    if [[ -f $file ]]; then
        base=${base:-$(get_field "$file" base)}
        remote=${remote:-$(get_field "$file" remote)}
        draft=${draft:-$(get_field "$file" draft)}
        [[ $set_title -eq 1 ]] || title=$(get_field "$file" title)
        [[ $set_at -eq 1 ]] || send_at=$(get_field "$file" send_at)
    fi
    remote=${remote:-origin}
    base=${base:-$(default_base "$repo" "$remote")}
    draft=${draft:-false}
    [[ $branch != "$base" ]] || die "Branch '$branch' is the base branch. Check out a feature branch first."

    local base_ref range
    base_ref=$(find_base_ref "$repo" "$base" "$remote")
    range=${base_ref:+$base_ref..$commit}
    if [[ -n $range && $(git -C "$repo" rev-list --count "$range") -eq 0 ]]; then
        die "Branch '$branch' has no commits ahead of '$base'. Nothing to send."
    fi
    if [[ $set_title -eq 0 && -z $title ]]; then
        title=$(default_title "$repo" "$range")
    fi

    git -C "$repo" update-ref "$(snapshot_ref "$branch")" "$commit"

    local message="Queued $id at ${commit:0:7}"
    if [[ -f $file ]]; then
        local old_commit
        old_commit=$(get_field "$file" commit)
        message="Updated $id at ${commit:0:7}"
        if [[ -n $old_commit && $old_commit != "$commit" ]]; then
            message="Updated $id, snapshot ${old_commit:0:7} → ${commit:0:7}"
        fi
    fi
    write_draft "$file" "$repo" "$branch" "$commit" "$base" "$remote" "$draft" "$title" "$body_tmp" "$send_at"

    echo "$message: ${title:-(no title)}${send_at:+ (scheduled $send_at)}" >&2
    echo "$file"

    if [[ $edit -eq 1 ]]; then
        open_editor "$file"
    fi
}

cmd_list() {
    local quiet=0
    while [[ $# -gt 0 ]]; do
        case $1 in
            -q | --quiet) quiet=1; shift ;;
            -h | --help) usage; exit 0 ;;
            *) usage_error "Unknown argument for list: $1" ;;
        esac
    done

    window_bounds > /dev/null

    local dir file id title flag repo branch commit
    local count=0
    dir=$(outbox_dir)
    shopt -s nullglob
    for file in "$dir"/*.md; do
        count=$((count + 1))
        id=$(basename "$file" .md)
        if [[ $quiet -eq 1 ]]; then
            echo "$id"
            continue
        fi
        title=$(get_field "$file" title)
        repo=$(get_field "$file" repo)
        branch=$(get_field "$file" branch)
        commit=$(get_field "$file" commit)
        flag=""
        [[ $(get_field "$file" draft) != "true" ]] || flag+="  [draft]"
        [[ -n $(get_body "$file") ]] || flag+="  [no body]"
        local at
        at=$(get_field "$file" send_at)
        case $(schedule_state "$at") in
            due) flag+="  [due since $at]" ;;
            later) flag+="  [scheduled $at]" ;;
            invalid) flag+="  [invalid send_at: $at]" ;;
        esac
        case $(branch_state "$repo" "$branch" "$commit") in
            missing) flag+="  [repo missing]" ;;
            deleted) flag+="  [branch deleted, snapshot kept]" ;;
            moved) flag+="  [branch moved, run add to refresh]" ;;
        esac
        echo "● $id"
        echo "    $branch @ ${commit:0:7} → $(get_field "$file" base)$flag"
        echo "    ${title:-(no title)}"
    done
    shopt -u nullglob

    [[ $quiet -eq 0 ]] || return 0
    if [[ $count -eq 0 ]]; then
        echo "Outbox is empty. Queue a branch with '$(basename "$0") add'."
        return 0
    fi

    local noun="drafts" window
    [[ $count -ne 1 ]] || noun="draft"
    window=$(business_window)
    echo
    if within_business_hours; then
        echo "$count $noun queued. Business hours ($window): '$(basename "$0") send --all' is open."
    else
        echo "$count $noun queued. Outside business hours ($window): 'send' needs --force."
    fi
}

single_draft_arg() {
    if [[ ${1:-} == "-h" || ${1:-} == "--help" ]]; then
        usage
        exit 0
    fi
    [[ $# -le 1 ]] || usage_error "Expected at most one draft"
    [[ ${1:-} != -* ]] || usage_error "Unknown option: $1"
}

cmd_show() {
    local stat=0 draft=""
    while [[ $# -gt 0 ]]; do
        case $1 in
            -h | --help) usage; exit 0 ;;
            --stat) stat=1; shift ;;
            -*) usage_error "Unknown option for show: $1" ;;
            *)
                [[ -z $draft ]] || usage_error "Expected at most one draft"
                draft=$1
                shift
                ;;
        esac
    done

    local file
    file=$(resolve_draft "$draft")
    cat "$file"

    if [[ $stat -eq 1 ]]; then
        local repo rev base_ref
        repo=$(get_field "$file" repo)
        read -r rev base_ref <<< "$(draft_range "$file")"
        echo
        git -C "$repo" diff --stat "$base_ref...$rev"
    fi
}

# Prints "<rev> <base_ref>" for the queued range of a draft.
draft_range() {
    local file=$1
    local repo branch commit base remote
    repo=$(get_field "$file" repo)
    branch=$(get_field "$file" branch)
    commit=$(get_field "$file" commit)
    base=$(get_field "$file" base)
    remote=$(get_field "$file" remote)
    remote=${remote:-origin}

    [[ -n $repo && -n $commit && -n $base ]] \
        || die "Draft header needs repo, commit, and base"
    [[ -d $repo ]] || die "Repository not found: $repo"

    # The snapshot ref pins the queued tip, so it survives branch deletion.
    # A hand-written draft has no snapshot; fall back to the pinned commit.
    local rev ref
    ref=$(snapshot_ref "$branch")
    if [[ -n $branch ]] && git -C "$repo" rev-parse --verify --quiet "$ref" > /dev/null; then
        rev=$ref
    elif git -C "$repo" cat-file -e "$commit^{commit}" 2> /dev/null; then
        rev=$commit
    else
        die "Snapshot and commit ${commit:0:7} are gone from $repo. Run 'add' again."
    fi

    local base_ref
    base_ref=$(find_base_ref "$repo" "$base" "$remote")
    [[ -n $base_ref ]] || die "Base '$base' is unknown in $repo"

    echo "$rev $base_ref"
}

cmd_diff() {
    local draft="" passthrough=()
    while [[ $# -gt 0 ]]; do
        case $1 in
            -h | --help)
                usage
                exit 0
                ;;
            --)
                shift
                passthrough+=("$@")
                break
                ;;
            -*)
                passthrough+=("$1")
                shift
                ;;
            *)
                if [[ -z $draft ]]; then
                    draft=$1
                else
                    passthrough+=("$1")
                fi
                shift
                ;;
        esac
    done

    local file repo rev base_ref
    file=$(resolve_draft "$draft")
    repo=$(get_field "$file" repo)
    read -r rev base_ref <<< "$(draft_range "$file")"

    git -C "$repo" diff "$base_ref...$rev" "${passthrough[@]}"
}

cmd_path() {
    single_draft_arg "$@"
    resolve_draft "${1:-}"
}

cmd_edit() {
    single_draft_arg "$@"
    local file
    file=$(resolve_draft "${1:-}")
    open_editor "$file"
}

cmd_drop() {
    local targets=() target file files=()
    while [[ $# -gt 0 ]]; do
        case $1 in
            -h | --help) usage; exit 0 ;;
            --) shift; targets+=("$@"); break ;;
            -*) usage_error "Unknown option for drop: $1" ;;
            *) targets+=("$1"); shift ;;
        esac
    done
    [[ ${#targets[@]} -gt 0 ]] || targets=("")

    # Resolve all first, so a typo drops nothing.
    for target in "${targets[@]}"; do
        file=$(resolve_draft "$target")
        files+=("$file")
    done
    for file in "${files[@]}"; do
        drop_snapshot "$(get_field "$file" repo)" "$(get_field "$file" branch)"
        rm -f "$file"
        echo "Dropped $(basename "$file" .md)"
    done
}

drop_snapshot() {
    [[ -d $1 && -n $2 ]] || return 0
    git -C "$1" update-ref -d "$(snapshot_ref "$2")" 2> /dev/null || true
}

# Prints "first_day last_day first_hour end_hour".
window_bounds() {
    local hours=${PR_OUTBOX_HOURS:-09-18} days=${PR_OUTBOX_DAYS:-1-5}
    local hs he ds de
    [[ $hours =~ ^([0-9]{1,2})-([0-9]{1,2})$ ]] \
        || die "PR_OUTBOX_HOURS must look like 09-18, got '$hours'"
    hs=$((10#${BASH_REMATCH[1]}))
    he=$((10#${BASH_REMATCH[2]}))
    ((hs < he && he <= 24)) \
        || die "PR_OUTBOX_HOURS must be an increasing range within 00-24, got '$hours'"
    [[ $days =~ ^([1-7])-([1-7])$ ]] \
        || die "PR_OUTBOX_DAYS must look like 1-5 (1=Monday, 7=Sunday), got '$days'"
    ds=${BASH_REMATCH[1]}
    de=${BASH_REMATCH[2]}
    ((ds <= de)) || die "PR_OUTBOX_DAYS must be an increasing range, got '$days'"
    echo "$ds $de $hs $he"
}

business_window() {
    local bounds ds de hs he
    local names=("" Mon Tue Wed Thu Fri Sat Sun)
    bounds=$(window_bounds)
    read -r ds de hs he <<< "$bounds"
    if [[ $ds -eq $de ]]; then
        printf '%s %02d:00-%02d:00\n' "${names[ds]}" "$hs" "$he"
    else
        printf '%s-%s %02d:00-%02d:00\n' "${names[ds]}" "${names[de]}" "$hs" "$he"
    fi
}

within_business_hours() {
    local bounds ds de hs he hour day
    bounds=$(window_bounds)
    read -r ds de hs he <<< "$bounds"
    hour=$((10#$(date +%H)))
    day=$(date +%u)
    ((day >= ds && day <= de && hour >= hs && hour < he))
}

# Return codes: 0 sent, 1 failed, 2 skipped, 3 quit.
send_one() {
    local file=$1 interactive=$2 dry_run=$3
    local id repo branch commit base remote draft title
    id=$(basename "$file" .md)
    repo=$(get_field "$file" repo)
    branch=$(get_field "$file" branch)
    commit=$(get_field "$file" commit)
    base=$(get_field "$file" base)
    remote=$(get_field "$file" remote)
    draft=$(get_field "$file" draft)
    title=$(get_field "$file" title)
    remote=${remote:-origin}

    echo "● $id"
    echo "    $branch → $base: ${title:-(no title)}"

    if [[ -z $repo || -z $branch || -z $commit || -z $base ]]; then
        echo "    ✗ Draft header needs repo, branch, commit, and base"
        return 1
    fi
    if [[ -z $title ]]; then
        echo "    ✗ Empty title. Set it with '$(basename "$0") edit $id'."
        return 1
    fi
    [[ -n $(get_body "$file") ]] || echo "    ! Empty body"
    if [[ ! -d $repo ]]; then
        echo "    ✗ Repository not found: $repo"
        return 1
    fi
    if ! git -C "$repo" cat-file -e "$commit^{commit}" 2> /dev/null; then
        echo "    ✗ Commit ${commit:0:7} is gone from $repo"
        return 1
    fi
    local state
    state=$(branch_state "$repo" "$branch" "$commit")
    if [[ $state == "moved" ]]; then
        echo "    ✗ Branch moved since it was queued at ${commit:0:7}"
        echo "      Refresh the snapshot: $(basename "$0") add $branch"
        return 1
    fi

    local GH_ARGS
    set_gh_args "$repo" "$remote" "$branch" "$base" "$title" "$draft"

    if [[ $dry_run -eq 1 ]]; then
        echo "    would run: git -C $(printf '%q' "$repo") push $remote ${commit:0:7}:refs/heads/$branch"
        echo "    would run: gh $(printf '%q ' "${GH_ARGS[@]}")--body-file <body>"
        return 0
    fi

    if [[ $interactive -eq 1 ]]; then
        local answer=""
        read -r -p "    Send? [y/N/q] " answer || true
        case $answer in
            y | Y | yes) ;;
            q | Q) return 3 ;;
            *) echo "    - Skipped"; return 2 ;;
        esac
    fi

    local push=(git -C "$repo" push --quiet "$remote" "$commit:refs/heads/$branch")
    if ! "${push[@]}"; then
        if ! fork_on_denied "$repo" "$remote"; then
            echo "    ✗ Push failed"
            return 1
        fi
        set_gh_args "$repo" "$remote" "$branch" "$base" "$title" "$draft"
        # GitHub creates a fork in the background.
        local attempt=1
        until "${push[@]}"; do
            if ((attempt++ == 5)); then
                echo "    ✗ Push to the new fork failed; the draft stays queued"
                return 1
            fi
            sleep 3
        done
    fi
    if [[ -z $state ]]; then
        git -C "$repo" branch --quiet --set-upstream-to "$remote/$branch" "$branch" 2> /dev/null || true
    fi

    local body_tmp url
    body_tmp=$(mktemp)
    get_body "$file" > "$body_tmp"
    if ! url=$(cd "$repo" && gh "${GH_ARGS[@]}" --body-file "$body_tmp"); then
        rm -f "$body_tmp"
        echo "    ✗ gh pr create failed; the draft stays queued"
        return 1
    fi
    rm -f "$body_tmp"

    local sent_dir
    sent_dir="$(outbox_dir)/sent"
    mkdir -p "$sent_dir"
    {
        echo "---"
        echo "url: $url"
        echo "sent: $(date '+%Y-%m-%d %H:%M %z')"
        tail -n +2 "$file"
    } > "$sent_dir/$id.$(date +%Y%m%d%H%M%S).md"
    rm -f "$file"
    drop_snapshot "$repo" "$branch"

    echo "    ✓ $url"
}

cmd_send() {
    local all=0 due=0 interactive=0 dry_run=0 force=0
    local targets=()

    while [[ $# -gt 0 ]]; do
        case $1 in
            -a | --all) all=1; shift ;;
            --due) due=1; shift ;;
            -i | --interactive) interactive=1; shift ;;
            -n | --dry-run) dry_run=1; shift ;;
            -f | --force) force=1; shift ;;
            -h | --help) usage; exit 0 ;;
            --) shift; targets+=("$@"); break ;;
            -*) usage_error "Unknown option for send: $1" ;;
            *) targets+=("$1"); shift ;;
        esac
    done

    if [[ $all -eq 1 && ${#targets[@]} -gt 0 ]]; then
        usage_error "Use either --all or draft names, not both"
    fi
    if [[ $due -eq 1 ]] && [[ $all -eq 1 || ${#targets[@]} -gt 0 ]]; then
        usage_error "--due takes no --all and no draft names"
    fi

    if [[ $all -eq 0 && $due -eq 0 && ${#targets[@]} -eq 0 ]] && ! git rev-parse --git-dir &> /dev/null; then
        usage_error "Not inside a git repository. Name a draft, or use --all."
    fi

    window_bounds > /dev/null
    local window
    window=$(business_window)
    if [[ $force -eq 0 && $dry_run -eq 0 ]] && ! within_business_hours; then
        [[ $due -eq 0 ]] || return 0
        die "It is $(date '+%a %H:%M'), outside business hours ($window)." \
            "The drafts stay queued. Use --force to send anyway."
    fi

    local files=() file target
    if [[ $due -eq 1 ]]; then
        shopt -s nullglob
        for file in "$(outbox_dir)"/*.md; do
            case $(schedule_state "$(get_field "$file" send_at)") in
                due) files+=("$file") ;;
                invalid) echo "Warning: invalid send_at in $file" >&2 ;;
            esac
        done
        shopt -u nullglob
        [[ ${#files[@]} -gt 0 ]] || return 0
    elif [[ $all -eq 1 ]]; then
        shopt -s nullglob
        files=("$(outbox_dir)"/*.md)
        shopt -u nullglob
        if [[ ${#files[@]} -eq 0 ]]; then
            echo "Outbox is empty."
            return 0
        fi
    elif [[ ${#targets[@]} -eq 0 ]]; then
        file=$(resolve_draft "")
        files=("$file")
    else
        for target in "${targets[@]}"; do
            file=$(resolve_draft "$target")
            files+=("$file")
        done
    fi

    [[ $dry_run -eq 1 ]] || check_dependencies gh

    local sent=0 failed=0 skipped=0 rc
    for file in "${files[@]}"; do
        # Nobody reviews a scheduled send, so an unfinished draft waits.
        if [[ $due -eq 1 && -z $(get_body "$file") ]]; then
            echo "● $(basename "$file" .md)"
            echo "    - Skipped: empty body"
            skipped=$((skipped + 1))
            continue
        fi
        rc=0
        send_one "$file" "$interactive" "$dry_run" || rc=$?
        case $rc in
            0) sent=$((sent + 1)) ;;
            2) skipped=$((skipped + 1)) ;;
            3) break ;;
            *) failed=$((failed + 1)) ;;
        esac
    done

    echo
    if [[ $dry_run -eq 1 ]]; then
        echo "Dry run: $sent ready, $failed with problems, $skipped skipped."
    else
        echo "Sent: $sent, failed: $failed, skipped: $skipped."
    fi
    [[ $failed -eq 0 ]]
}

main() {
    local command=${1:-list}
    [[ $# -eq 0 ]] || shift
    case $command in
        -h | --help | help) usage; exit 0 ;;
    esac

    check_dependencies git

    case $command in
        add) cmd_add "$@" ;;
        list | ls) cmd_list "$@" ;;
        show) cmd_show "$@" ;;
        diff) cmd_diff "$@" ;;
        path) cmd_path "$@" ;;
        edit) cmd_edit "$@" ;;
        drop | rm) cmd_drop "$@" ;;
        send) cmd_send "$@" ;;
        *) usage_error "Unknown command: $command. Commands: add, list, show, diff, path, edit, drop, send." ;;
    esac
}

main "$@"
