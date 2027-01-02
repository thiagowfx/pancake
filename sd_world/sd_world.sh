#!/usr/bin/env bash
set -uo pipefail

# set -e is intentionally omitted to allow the script to continue running and
# attempt all upgrades, even if some fail. This allows for a comprehensive
# summary of successes and failures at the end.

usage() {
    local cmd
    cmd=$(basename "$0")
    cat << EOF
Usage: $cmd [OPTIONS]

Perform a full system upgrade across different operating systems and package managers.

This script detects the current operating system and available package managers,
then performs comprehensive system upgrades. It handles multiple package managers
gracefully and provides a summary of upgrade results. Supported systems and
package managers: Linux (Alpine apk, Arch pacman, Debian/Ubuntu apt),
macOS (Homebrew brew, Mac App Store mas, System Updates
softwareupdate), Cross-platform (Claude Code, pi, myrepos), and
Editors (Neovim lazy.nvim, VS Code extensions).

For myrepos, it updates the repositories in ~/.mrconfig, then those in each
.mrconfig file listed in ~/.mrtrust.

OPTIONS:
    -h, --help    Show this help message and exit

EXAMPLES:
    $cmd              Upgrade all available package managers
    $cmd --help       Show this help

EXIT CODES:
    0    All available package managers upgraded successfully
    1    Some package managers failed to upgrade or none were found
EOF
}

if [[ "${1:-}" == "-h" ]] || [[ "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

# Track current upgrade for diagnostics
CURRENT_UPGRADE=""

# Global counters for diagnostics
total_managers=0
successful_managers=0
failed_managers=0
failed_list=()

cleanup_and_exit() {
    for job in $(jobs -p 2>/dev/null); do
        kill -TERM "$job" 2>/dev/null || kill -KILL "$job" 2>/dev/null
    done

    echo ""

    if [[ -n "$CURRENT_UPGRADE" ]]; then
        log_warning "Interrupted during $CURRENT_UPGRADE upgrade"
    fi
    log_warning "Script interrupted by user"

    if [[ $total_managers -gt 0 ]]; then
        echo ""
        log "Interrupt Summary:"
        echo "Processed: $total_managers package managers"
        echo "Successful: $successful_managers"
        echo "Failed: $failed_managers"

        if [[ ${#failed_list[@]} -gt 0 ]]; then
            echo "Failed upgrades: ${failed_list[*]}"
        fi

        local skipped=$((total_managers - successful_managers - failed_managers))
        if [[ $skipped -gt 0 ]]; then
            echo "Interrupted/Skipped: $skipped"
        fi
    fi

    exit 130
}


trap 'cleanup_and_exit' SIGINT

log() {
    echo "$(tput bold)$(tput setaf 4)$*$(tput sgr0)"  # Bold blue
}

log_success() {
    echo "$(tput bold)$(tput setaf 2)✓ $*$(tput sgr0)"  # Bold green
}

log_error() {
    echo "$(tput bold)$(tput setaf 1)✗ $*$(tput sgr0)"  # Bold red
}

log_warning() {
    echo "$(tput bold)$(tput setaf 3)⚠ $*$(tput sgr0)"  # Bold yellow
}

run_upgrade() {
    local manager_name="$1"
    shift

    CURRENT_UPGRADE="$manager_name"
    log "Upgrading $manager_name..."
    log "Running: $*"

    local exit_code=0
    eval "$*" || exit_code=$?
    CURRENT_UPGRADE=""

    if [[ $exit_code -eq 0 ]]; then
        log_success "$manager_name upgrade completed successfully"
        return 0
    fi

    if [[ $exit_code -ge 128 ]]; then
        # Interrupted by signal - clean up and show diagnostics
        echo ""
        log_warning "$manager_name upgrade interrupted"
        cleanup_and_exit
    fi

    log_error "$manager_name upgrade failed"
    return 1
}

check_and_run() {
    local check_cmd="$1"
    local manager_name="$2"
    shift 2

    if command -v "$check_cmd" >/dev/null 2>&1; then
        run_upgrade "$manager_name" "$@"
    else
        return 2  # Not available
    fi
}

# mr reads only ~/.mrconfig and the .mrconfig of the current directory (or its
# parents). ~/.mrtrust grants trust, but does not make mr visit the listed files.
# shellcheck disable=SC2329  # invoked through run_upgrade's eval
update_myrepos() {
    local status=0 config

    (cd ~ && mr --stats update) || status=1

    [[ -f ~/.mrtrust ]] || return "$status"

    # fd 3 keeps stdin free for mr
    while read -r config <&3 || [[ -n "$config" ]]; do
        [[ "$config" == \#* ]] && continue
        config="${config/#\~\//$HOME/}"
        [[ "$config" == */.mrconfig && "$config" != "$HOME/.mrconfig" && -f "$config" ]] || continue
        log "Updating $config..."
        (cd "${config%/*}" && mr --stats update) || status=1
    done 3< ~/.mrtrust

    return "$status"
}

# pacman -Qtdq exits 1 when no orphans exist.
# shellcheck disable=SC2329  # invoked through run_upgrade's eval
upgrade_pacman() {
    sudo pacman -Syu --noconfirm || return 1

    local orphans
    orphans=$(pacman -Qtdq || true)
    [[ -z "$orphans" ]] || echo "$orphans" | sudo pacman -Rns --noconfirm -
}

handle_upgrade_result() {
    local exit_code=$?
    local manager_name="$1"

    if [[ $exit_code -eq 0 ]]; then
        successful_managers=$((successful_managers + 1))
    elif [[ $exit_code -eq 1 ]]; then
        failed_managers=$((failed_managers + 1))
        failed_list+=("$manager_name")
    fi

    if [[ $exit_code -ne 2 ]]; then
        total_managers=$((total_managers + 1))
        echo ""
    fi
}

main() {
    log "Starting system upgrade..."
    echo ""

    case "$(uname)" in
        Linux)
            log "Detected Linux system"
            echo ""

            # Alpine Linux
            check_and_run "apk" "Alpine (apk)" "doas apk update && doas apk upgrade"
            handle_upgrade_result "Alpine (apk)"

            # Arch Linux
            check_and_run "pacman" "Arch (pacman)" upgrade_pacman
            handle_upgrade_result "Arch (pacman)"

            # Debian/Ubuntu
            check_and_run "apt" "Debian/Ubuntu (apt)" "sudo apt update && sudo apt upgrade -y && sudo apt autoremove -y"
            handle_upgrade_result "Debian/Ubuntu (apt)"
            ;;

        Darwin)
            log "Detected macOS system"
            echo ""

            # Homebrew
            check_and_run "brew" "Homebrew" "brew upgrade -y --fetch-HEAD && brew autoremove && brew cleanup"
            handle_upgrade_result "Homebrew"

            # Mac App Store
            check_and_run "mas" "Mac App Store" mas upgrade
            handle_upgrade_result "Mac App Store"

            # System Updates
            check_and_run "softwareupdate" "System Updates" softwareupdate --install --safari-only
            handle_upgrade_result "System Updates"
            ;;

        *)
            log_error "Unsupported operating system: $(uname)"
            exit 1
            ;;
    esac

    # Cross-platform tools (run after OS-specific upgrades)
    check_and_run "claude" "Claude Code" claude update
    handle_upgrade_result "Claude Code"

    check_and_run "pi" "pi" pi update --extensions
    handle_upgrade_result "pi"

    check_and_run "mr" "myrepos" update_myrepos
    handle_upgrade_result "myrepos"

    check_and_run "nvim" "Neovim (lazy.nvim)" NVIM_LOG_FILE=/dev/null nvim --headless '+Lazy! sync' +qa
    handle_upgrade_result "Neovim (lazy.nvim)"

    check_and_run "code" "VS Code (extensions)" code --update-extensions
    handle_upgrade_result "VS Code (extensions)"

    echo ""
    log "Upgrade Summary:"
    echo "Successfully upgraded: $successful_managers/$total_managers package managers"

    if [[ ${#failed_list[@]} -gt 0 ]]; then
        echo "Failed upgrades: ${failed_list[*]}"
    fi

    if [[ $total_managers -eq 0 ]]; then
        log_error "No package managers found on this system."
        exit 1
    elif [[ $successful_managers -eq $total_managers ]]; then
        log_success "All package managers upgraded successfully!"
        exit 0
    else
        log_error "Some package managers failed to upgrade."
        exit 1
    fi
}

main "$@"
