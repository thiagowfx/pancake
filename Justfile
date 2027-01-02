exec TOOL="" *args:
    @exec {{ TOOL }}/{{ TOOL }}.sh {{ args }}

# Regenerate man pages into man/ (requires help2man)
man VERSION="":
    #!/usr/bin/env bash
    set -euo pipefail

    version="{{ VERSION }}"
    if [[ -z "$version" ]]; then
        version=$(git describe --tags --abbrev=0 2>/dev/null || echo "HEAD")
    fi

    # Pin the .TH date to the version month: deterministic output lets CI
    # fail on stale pages without false positives at month boundaries
    th_date=""
    if [[ "$version" =~ ^([0-9]{4})\.([0-9]{2})\. ]]; then
        months=(unused January February March April May June July August September October November December)
        th_date="${months[10#${BASH_REMATCH[2]}]} ${BASH_REMATCH[1]}"
    fi

    mkdir -p man
    # help2man derives the page name from argv[0], so invoke each script
    # through a symlink that uses the installed command name
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' EXIT
    grep -oE '\["[a-z_0-9]+", "[a-z_0-9.]+", "[a-z_0-9-]+"\]' Formula/pancake.rb | while IFS= read -r triple; do
        IFS=, read -r dir file cmd <<< "$(tr -d '[]" ' <<< "$triple")"
        chmod +x "$dir/$file"
        ln -sf "$(pwd)/$dir/$file" "$tmpdir/$cmd"
        help2man --no-info --no-discard-stderr \
            --version-string="$version" \
            --output="man/${cmd}.1" \
            --name="$cmd" \
            "$tmpdir/$cmd"
        if [[ -n "$th_date" ]]; then
            sed -i.bak -E "s|^(\.TH [^ ]+ \"[^\"]*\") \"[^\"]*\"|\1 \"$th_date\"|" "man/${cmd}.1"
            rm "man/${cmd}.1.bak"
        fi
    done
    echo "✓ Generated man pages (version ${version})"


# Release a new version (defaults to today's date in YYYY.MM.DD.N format)
release TAG="":
    #!/usr/bin/env bash
    set -euo pipefail

    # Use provided tag or auto-increment today's date
    if [[ -z "{{ TAG }}" ]]; then
        base_date=$(date +%Y.%m.%d)

        # Find existing tags for today and get the highest micro version
        existing_tags=$(git tag -l "${base_date}*" | sort -V)

        if [[ -z "$existing_tags" ]]; then
            # No tags for today, start with .0
            version="${base_date}.0"
        else
            # Get the last (highest) tag for today
            last_tag=$(echo "$existing_tags" | tail -n 1)

            # Extract micro version number (everything after the second dot)
            if [[ "$last_tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.([0-9]+)$ ]]; then
                # Format: YYYY.MM.DD.N
                micro=${BASH_REMATCH[1]}
                next_micro=$((micro + 1))
                version="${base_date}.${next_micro}"
            elif [[ "$last_tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                # Format: YYYY.MM.DD (old format without micro)
                version="${base_date}.1"
            else
                # Unknown format, start fresh
                version="${base_date}.0"
            fi
        fi
    else
        version="{{ TAG }}"
    fi

    echo "Creating release ${version}..."

    # Check if tag already exists
    if git rev-parse "${version}" >/dev/null 2>&1; then
        echo "Error: Tag ${version} already exists"
        exit 1
    fi

    if [[ -n "$(git status --porcelain)" ]]; then
        echo "Error: working tree is not clean"
        exit 1
    fi

    # The Formula sha256 depends on the tag tarball, so only release.yml can
    # bump it. The APKBUILD has no checksums, so bump it before the tag.
    sed -i.bak "s|^pkgver=.*|pkgver=${version}|" APKBUILD
    rm APKBUILD.bak
    if ! git diff --quiet APKBUILD; then
        git commit -m "chore: bump APKBUILD to ${version}" APKBUILD
    fi
    # Bake the release version into the man pages
    just man "${version}"
    git add man/
    if ! git diff --cached --quiet; then
        git commit -m "chore: regenerate man pages for ${version}"
    fi



    git tag "${version}"
    git push --atomic origin HEAD "${version}"

    echo "✓ Tag ${version} created and pushed"
    echo "✓ GitHub Actions will update the formula automatically"
    echo ""
    echo "Monitor the workflow at:"
    echo "https://github.com/thiagowfx/pancake/actions/workflows/release.yml"

# Update the repo, then upgrade the installed package

update:
    #!/usr/bin/env bash
    set -euo pipefail

    git pull --rebase

    if [[ "$OSTYPE" == "darwin"* ]]; then
        just upgrade
    elif grep -qi "alpine" /etc/os-release 2>/dev/null; then
        abuild checksum
        abuild -r
    else
        echo "Error: unsupported OS ($OSTYPE)"
        exit 1
    fi

# Upgrade the brew installation to the latest tap version
upgrade:
    #!/usr/bin/env bash
    set -euo pipefail

    # Narrow alternative to `brew update`: only the pancake tap is relevant
    tap_repo="$(brew --repository thiagowfx/pancake)"
    git -C "$tap_repo" pull --ff-only
    HOMEBREW_NO_AUTO_UPDATE=1 brew upgrade -y pancake
