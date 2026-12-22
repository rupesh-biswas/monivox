#!/bin/zsh
# MoniVox installer. On its own it downloads the signed app, from a clone it builds the app:
#   ./install.sh            install to ~/Applications, start now and at every login
#   ./install.sh build      build only (build/MoniVox.app)
#   ./install.sh uninstall  put brightness and color back, stop and remove
set -euo pipefail

NAME=MoniVox
# The command, the download and the repository.
SLUG=monivox
# Never changes, so macOS sees an update.
ID=io.github.rupesh-biswas.monivox
OLD_ID=io.github.rupesh-biswas.displaymatch
DOWNLOAD="https://github.com/rupesh-biswas/$SLUG/releases/latest/download/$SLUG.zip"
# SHA-1 of the certificate that signs every release. Only GitHub has the key.
CERTIFICATE=
MIN_MACOS=26.0
MIN_SDK=26
APP="$HOME/Applications/$NAME.app"
# On most disks the same folder.
FIRST_APP="$HOME/Applications/Monivox.app"
AGENTS="$HOME/Library/LaunchAgents"
LOG="$HOME/Library/Logs/$NAME.log"
DATA="$HOME/Library/Application Support/$NAME"
CLI_LINK="$HOME/.local/bin/$SLUG"

fail() {
    print -u2 "$1"
    exit 1
}

# curl sets no quarantine flag, so macOS does not check the download. This does.
download_app() {
    echo "Downloading $NAME…"
    curl -fsSL "$DOWNLOAD" -o "$1/app.zip" || fail "The download failed. Nothing was changed."
    ditto -x -k "$1/app.zip" "$1" 2>/dev/null &&
        codesign --verify --deep --strict -R="identifier \"$ID\" and certificate leaf = H\"$CERTIFICATE\"" "$1/$NAME.app" 2>/dev/null ||
        fail "The download is damaged or not signed by the maker of $NAME. Nothing was changed."
}

check_mac() {
    autoload -Uz is-at-least
    [[ "$(sysctl -n hw.optional.arm64 2>/dev/null)" == 1 ]] || fail "$NAME needs a Mac with Apple silicon."
    is-at-least "$MIN_MACOS" "$(sw_vers -productVersion)" || fail "$NAME needs macOS $MIN_MACOS or later."
}

check_build_tools() {
    if ! xcode-select -p >/dev/null 2>&1; then
        xcode-select --install >/dev/null 2>&1 || true
        fail "Building needs Apple's Command Line Tools. Click Install in the window that opened, then run this again."
    fi
    is-at-least "$MIN_SDK" "$(xcrun --show-sdk-version)" || fail "Update the Command Line Tools in System Settings > General > Software Update, then run this again."
}

# The designated requirement is what macOS ties the permission to; empty when nothing is installed.
designated_requirement() {
    codesign -d -r- "$1" 2>&1 | sed -n 's/^#* *designated => //p'
}

build() {
    local app="build/$NAME.app"
    local tools="$app/Contents/MacOS"
    rm -rf build
    mkdir -p "$tools" "$app/Contents/Resources" build/AppIcon.iconset
    cp src/Info.plist "$app/Contents/Info.plist"

    local warnings=(-arch arm64 -fobjc-arc -Wall -Wextra -Werror -O2 "-mmacosx-version-min=$MIN_MACOS")
    clang $warnings src/ddc.m -framework Foundation -framework IOKit -o "$tools/ddc"
    clang $warnings src/volume-keys.m -framework AppKit -framework ApplicationServices -framework CoreAudio -framework IOKit -o "$tools/volume-keys"
    clang $warnings -c src/engine.m -o build/engine.o
    clang $warnings -c src/sound.m -o build/sound.o
    swiftc -O -swift-version 5 -parse-as-library -target "arm64-apple-macos$MIN_MACOS" -import-objc-header src/sound.h \
        src/app.swift src/window.swift src/sound.swift build/engine.o build/sound.o \
        -framework AppKit -framework CoreAudio -framework IOKit -o "$tools/$NAME"

    clang $warnings src/mkicon.m -framework AppKit -o build/mkicon
    build/mkicon build/icon1024.png
    local px
    for px in 16 32 128 256 512; do
        sips -z $px $px build/icon1024.png --out "build/AppIcon.iconset/icon_${px}x${px}.png" >/dev/null
        sips -z $((px * 2)) $((px * 2)) build/icon1024.png --out "build/AppIcon.iconset/icon_${px}x${px}@2x.png" >/dev/null
    done
    iconutil -c icns build/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"

    local identity="${SIGN_IDENTITY:--}"
    codesign --force --sign "$identity" "$tools/ddc" "$tools/volume-keys"
    codesign --force --sign "$identity" --identifier "$ID" "$app"
    codesign --verify --strict "$app"
    echo "built $app"
}

# usage: stop_app <login agent> <program>. Asked to stop, the app first puts every screen back, which takes a few seconds.
# -i, because the first version was Monivox.app: for most disks the same folder in other letters.
stop_app() {
    launchctl bootout "gui/$(id -u)/$1" 2>/dev/null || true
    pkill -TERM -if "$2" || true
    local tries=100
    while pgrep -qif "$2" && (( tries-- > 0 )); do
        sleep 0.1
    done
    pkill -KILL -if "$2" || true
}

# After stop_app: taking the permission from a running key listener can freeze all input.
# Before an app is deleted: macOS finds the permission only while an app with this ID exists.
reset_permission() {
    tccutil reset Accessibility "$ID" >/dev/null 2>&1 || true
}

# This command line tool came before the app. Its own "normal" gives auto-brightness and True Tone back.
remove_displaymatch() {
    local tool="$HOME/Library/Application Support/displaymatch/bin/displaymatch"
    stop_app "$OLD_ID" "$tool"
    if [[ -x "$tool" ]]; then
        "$tool" normal >/dev/null 2>&1 || true
    fi
    rm -f "$tool" "${tool:h}/ddc" "$AGENTS/$OLD_ID.plist"
    rm -f "$HOME/.local/bin/displaymatch" || true
}

# usage: install_app <new app>
install_app() {
    mkdir -p "$HOME/Applications" "$AGENTS"
    [[ -w "$HOME/Applications" && -w "$AGENTS" ]] || fail "Cannot write to $HOME/Applications or $AGENTS. Nothing was changed."
    # macOS ties the permission to the signature. A new signature needs the switch turned on once more.
    local before="$FIRST_APP"
    [[ -d "$APP" ]] && before="$APP"
    local new_signature=""
    if [[ -d "$before" && "$(designated_requirement "$before")" != "$(designated_requirement "$1")" ]]; then
        new_signature=1
    fi
    # The first version was nothing but the volume keys, so they stay on.
    if [[ -d "$before" && ! -e "$before/Contents/MacOS/volume-keys" ]]; then
        defaults write "$ID" volumeKeys -bool true
    fi
    stop_app "$ID" "$APP/Contents/MacOS/$NAME"
    remove_displaymatch
    if [[ -n "$new_signature" ]]; then
        reset_permission
        echo "New signature: if you use the volume keys, switch on $NAME in Accessibility settings again."
    fi
    rm -rf "$FIRST_APP" "$APP"
    # Moved, not copied, so Spotlight shows one app.
    mv "$1" "$APP"
    cat > "$AGENTS/$ID.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$ID</string>
    <key>ProgramArguments</key>
    <array><string>$APP/Contents/MacOS/$NAME</string><string>--background</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>ProcessType</key><string>Interactive</string>
    <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
PLIST
    launchctl bootstrap "gui/$(id -u)" "$AGENTS/$ID.plist"
    # The app works without its command line tool.
    { mkdir -p "${CLI_LINK:h}" && ln -sf "$APP/Contents/MacOS/volume-keys" "$CLI_LINK"; } || print -u2 "Could not create $CLI_LINK, so the command line tool is missing."
    echo "Installed and started. Open $NAME from Spotlight or its two screens in the menu bar. Log: $LOG"
}

uninstall_app() {
    stop_app "$ID" "$APP/Contents/MacOS/$NAME"
    remove_displaymatch
    reset_permission
    rm -f "$AGENTS/$ID.plist"
    rm -f "$CLI_LINK" || true
    rm -rf "$FIRST_APP" "$APP"
    echo "Removed $NAME. Monitor Settings you changed stay on the monitor. Your saved values stay in $DATA."
    echo "If the lid was closed, switch auto-brightness and True Tone on again in System Settings > Displays."
}

main() {
    [[ "$(id -u)" != 0 ]] || fail "Run this without sudo. Nothing was changed."
    local task="${1:-install}"
    case "$task" in
        install|build) check_mac ;;
        uninstall) uninstall_app; return ;;
        *) fail "usage: ./install.sh [install|build|uninstall]" ;;
    esac
    # As one line from the web there is no file, and sources in the current folder are not ours.
    local folder="${ZSH_ARGZERO:A:h}"
    if [[ "${ZSH_ARGZERO:t}" == install.sh && -f "$folder/src/engine.m" ]]; then
        cd "$folder"
        check_build_tools
        build
        [[ "$task" == build ]] || install_app "build/$NAME.app"
        return
    fi
    [[ "$task" == install ]] || fail "To build without installing, clone the repository first."
    folder="$(mktemp -d)"
    trap "rm -rf '$folder'" EXIT
    download_app "$folder"
    install_app "$folder/$NAME.app"
}

main "$@"
