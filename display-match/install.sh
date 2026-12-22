#!/bin/zsh
# displaymatch installer.
#   ./install.sh            build, install, start at login
#   ./install.sh build      build only (build/)
#   ./install.sh uninstall  restore normal screen settings, stop and remove
set -euo pipefail
cd "$(dirname "$0")"

LABEL=io.github.rupesh-biswas.displaymatch
BIN_DIR="$HOME/Library/Application Support/displaymatch/bin"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/displaymatch.log"
CLI_LINK="$HOME/.local/bin/displaymatch"

build() {
    mkdir -p build
    clang -fobjc-arc -Wall -Wextra -Werror -O2 displaymatch.m -framework AppKit -o build/displaymatch
    clang -fobjc-arc -Wall -Wextra -Werror -O2 ddc.m -framework Foundation -framework IOKit -o build/ddc
    echo "built build/displaymatch and build/ddc"
}

stop_agent() {
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
}

install_tool() {
    build
    stop_agent
    mkdir -p "$BIN_DIR" "$HOME/Library/LaunchAgents" "$(dirname "$CLI_LINK")"
    install -m 755 build/displaymatch build/ddc "$BIN_DIR/"
    # A wrapper, not a symlink: displaymatch finds ddc next to its own path.
    printf '#!/bin/sh\nexec "%s/displaymatch" "$@"\n' "$BIN_DIR" > "$CLI_LINK"
    chmod 755 "$CLI_LINK"
    cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array><string>$BIN_DIR/displaymatch</string><string>watch</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
PLIST
    launchctl bootstrap "gui/$(id -u)" "$AGENT"
    echo "Installed and started. Tune with: displaymatch tune (needs $(dirname "$CLI_LINK") on PATH). Log: $LOG"
}

uninstall_tool() {
    stop_agent
    if [[ -x "$BIN_DIR/displaymatch" ]]; then
        "$BIN_DIR/displaymatch" normal || true
    fi
    rm -f "$AGENT" "$CLI_LINK" "$BIN_DIR/displaymatch" "$BIN_DIR/ddc"
    echo "Removed displaymatch. Saved values stay in ~/Library/Application Support/displaymatch."
}

case "${1:-install}" in
    build) build ;;
    install) install_tool ;;
    uninstall) uninstall_tool ;;
    *) echo "usage: ./install.sh [install|build|uninstall]" >&2; exit 2 ;;
esac
