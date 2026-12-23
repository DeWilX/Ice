#!/bin/bash
# Installs or updates the DeWilX fork of Ice:
#   curl -fsSL https://raw.githubusercontent.com/DeWilX/Ice/main/install.sh | bash
set -euo pipefail

main() {
    local url="${ICE_ZIP_URL:-https://github.com/DeWilX/Ice/releases/latest/download/Ice.zip}"
    local app="/Applications/Ice.app"
    local team="H5SNT7TBLX"
    local work new major

    major="$(sw_vers -productVersion | cut -d. -f1)"
    if [ "$major" -lt 14 ]; then
        echo "Ice needs macOS 14 or later." >&2
        exit 1
    fi

    work="$(mktemp -d)"
    echo "Downloading Ice…"
    curl -fL --progress-bar "$url" -o "$work/Ice.zip"
    ditto -x -k "$work/Ice.zip" "$work/new"
    new="$work/new/Ice.app"

    # Only install a build that is intact and signed by this fork's developer.
    if ! codesign --verify --deep --strict \
        -R="anchor apple generic and certificate leaf[subject.OU] = \"$team\"" "$new"; then
        echo "The download's signature is not valid. Nothing was changed." >&2
        exit 1
    fi

    if pgrep -xq Ice; then
        echo "Quitting Ice…"
        osascript -e 'tell application "Ice" to quit' >/dev/null 2>&1 || true
        for _ in $(seq 1 20); do pgrep -xq Ice || break; sleep 0.5; done
        if pgrep -xq Ice; then
            echo "Ice is still running. Quit it and run this again." >&2
            exit 1
        fi
    fi

    if [ -e "$app" ]; then
        if ! mv "$app" "$HOME/.Trash/Ice (replaced $(date +%Y-%m-%d\ %H.%M.%S)).app"; then
            echo "Could not replace $app. Move it to the Trash yourself and run this again." >&2
            open "$app"
            exit 1
        fi
        echo "The previous version is in the Trash."
    fi
    ditto "$new" "$app"
    open "$app"
    echo "Installed Ice $(defaults read "$app/Contents/Info" CFBundleShortVersionString)."
    echo "If Ice asks, allow it in System Settings > Privacy & Security."
}

main
