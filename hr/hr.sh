#!/usr/bin/env bash
set -euo pipefail

usage() {
    local cmd
    cmd=$(basename "$0")
    cat << EOF
Usage: $cmd [OPTIONS] NAME...

Rename the current terminal workspace.

Inside Herdr, renames the current space. Inside Ghostty, renames the current
tab. Herdr takes precedence when run in both. All arguments join with spaces.
An empty name restores the automatic name.

OPTIONS:
    -h, --help    Show this help message and exit

PREREQUISITES:
    - Herdr: 'herdr-app' must be in PATH
    - Ghostty: macOS, with Automation permission for the calling terminal

EXAMPLES:
    $cmd api            Name it "api"
    $cmd my space       Name it "my space"
    $cmd ""             Restore the automatic name

EXIT CODES:
    0    Renamed successfully
    1    Rename failed or no supported terminal detected
    2    Usage error
EOF
}

rename_herdr() {
    if ! command -v herdr-app &> /dev/null; then
        echo "Error: herdr-app not found in PATH" >&2
        return 1
    fi
    herdr-app "do" space.rename --name "$1"
}

rename_ghostty() {
    if ! command -v osascript &> /dev/null; then
        echo "Error: osascript not found (Ghostty tab renaming requires macOS)" >&2
        return 1
    fi
    osascript -l JavaScript - "$1" << 'JXA'
function run(argv) {
    const ghostty = Application("Ghostty");
    ghostty.frontWindow().selectedTab().nameOverride = argv[0];
}
JXA
}

main() {
    if [[ "${1:-}" == "-h" ]] || [[ "${1:-}" == "--help" ]]; then
        usage
        exit 0
    fi

    if [[ $# -eq 0 ]]; then
        usage >&2
        exit 2
    fi

    local name="$*"

    if [[ -n "${HC_TERMINAL_ID:-}" ]]; then
        rename_herdr "$name"
    elif [[ "${TERM_PROGRAM:-}" == "ghostty" ]]; then
        rename_ghostty "$name"
    else
        echo "Error: not running inside Herdr or Ghostty" >&2
        exit 1
    fi
}

main "$@"
