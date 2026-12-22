#!/bin/zsh
# Display Match installer.
#   ./install.sh            build, install to ~/Applications, start now and at every login
#   ./install.sh build      build only (build/Display Match.app)
#   ./install.sh uninstall  put brightness and color back, stop and remove
set -euo pipefail
cd "$(dirname "$0")"

NAME="Display Match"
ID=io.github.rupesh-biswas.displaymatch
MIN_MACOS=15.0
APP="$HOME/Applications/$NAME.app"
AGENT="$HOME/Library/LaunchAgents/$ID.plist"
LOG="$HOME/Library/Logs/displaymatch.log"
DATA="$HOME/Library/Application Support/displaymatch"

build() {
    local app="build/$NAME.app"
    rm -rf build
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" build/AppIcon.iconset
    cp Info.plist "$app/Contents/Info.plist"

    local warnings=(-fobjc-arc -Wall -Wextra -Werror -O2 "-mmacosx-version-min=$MIN_MACOS")
    clang $warnings ddc.m -framework Foundation -framework IOKit -o "$app/Contents/MacOS/ddc"
    clang $warnings -c engine.m -o build/engine.o
    swiftc -O -swift-version 5 -parse-as-library -target "arm64-apple-macos$MIN_MACOS" -import-objc-header engine.h \
        app.swift window.swift build/engine.o -framework AppKit -framework IOKit -o "$app/Contents/MacOS/DisplayMatch"

    clang $warnings mkicon.m -framework AppKit -o build/mkicon
    build/mkicon build/icon1024.png
    local px
    for px in 16 32 128 256 512; do
        sips -z $px $px build/icon1024.png --out "build/AppIcon.iconset/icon_${px}x${px}.png" >/dev/null
        sips -z $((px * 2)) $((px * 2)) build/icon1024.png --out "build/AppIcon.iconset/icon_${px}x${px}@2x.png" >/dev/null
    done
    iconutil -c icns build/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"

    codesign --force --sign - "$app/Contents/MacOS/ddc"
    codesign --force --sign - --identifier "$ID" "$app"
    codesign --verify --strict "$app"
    echo "built $app"
}

# Asked to stop, the app first puts every screen back, which takes a few seconds.
stop_app() {
    launchctl bootout "gui/$(id -u)/$ID" 2>/dev/null || true
    pkill -TERM -f "$APP/Contents/MacOS/DisplayMatch" || true
    local tries=100
    while pgrep -qf "$APP/Contents/MacOS/DisplayMatch" && (( tries-- > 0 )); do
        sleep 0.1
    done
    pkill -KILL -f "$APP/Contents/MacOS/DisplayMatch" || true
}

install_app() {
    build
    stop_app
    # The first version was a command line tool.
    rm -rf "$DATA/bin" "$HOME/.local/bin/displaymatch"
    mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
    rm -rf "$APP"
    # Moved, not copied, so Spotlight shows one app.
    mv "build/$NAME.app" "$APP"
    cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$ID</string>
    <key>ProgramArguments</key>
    <array><string>$APP/Contents/MacOS/DisplayMatch</string><string>--background</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>ProcessType</key><string>Interactive</string>
    <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
PLIST
    launchctl bootstrap "gui/$(id -u)" "$AGENT"
    echo "Installed and started. Open $NAME from Spotlight or the sun in the menu bar. Log: $LOG"
}

uninstall_app() {
    stop_app
    rm -f "$AGENT"
    rm -rf "$APP"
    echo "Removed $NAME. Monitor Settings you changed stay on the monitor. Your saved values stay in $DATA."
}

case "${1:-install}" in
    build) build ;;
    install) install_app ;;
    uninstall) uninstall_app ;;
    *) echo "usage: ./install.sh [install|build|uninstall]" >&2; exit 2 ;;
esac
