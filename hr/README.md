# hr

Rename the current terminal workspace.

## Usage

```bash
hr [OPTIONS] NAME...
```

## Options

- `-h, --help`: Show help message and exit

## Description

- **Herdr** (`HC_TERMINAL_ID` is set): renames the current space with `herdr-app do space.rename`.
- **Ghostty** (`TERM_PROGRAM=ghostty`): renames the selected tab of the front window through `osascript` (`name override`).

- **cmux** (`CMUX_SURFACE_ID` is set): renames the current workspace with `cmux rename-workspace`.

Precedence: Herdr, cmux, Ghostty (cmux is built on Ghostty, so it must come first). All arguments join with spaces. An empty name restores the automatic name.

Ghostty needs Automation permission for the calling terminal. It targets the front window, so run it from the focused tab.

## Examples

```bash
hr api          # name it "api"
hr my space     # name it "my space"
hr ""           # back to the automatic name
```
