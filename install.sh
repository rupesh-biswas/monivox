#!/bin/zsh
# MoniVox installer. On its own it downloads the signed app, from a clone it builds the app:
#   ./install.sh            install to ~/Applications, start now and at every login
#   ./install.sh build      build only (build/MoniVox.app)
#   ./install.sh uninstall  put brightness and color back, stop and remove
# The app carries a copy and calls it. This is the only file that uses the network:
#   install.sh look              print the newest version if it is newer than this app
#   install.sh update [quietly]  install it, quietly means without opening the window
# Every version must keep "install [quietly]", because the earlier one calls that in the app it downloaded.
set -euo pipefail

NAME=MoniVox
# The command, the download and the repository.
SLUG=monivox
# Never changes, so macOS sees an update.
ID=io.github.rupesh-biswas.monivox
OLD_ID=io.github.rupesh-biswas.displaymatch
RELEASES="https://github.com/rupesh-biswas/$SLUG/releases"
DOWNLOAD="$RELEASES/latest/download/$SLUG.zip"
# SHA-1 of the certificate that signs every release. Only GitHub has the key.
CERTIFICATE=48936EC3C69684B2C71BFCB1A93E3CA4B7B0D2F7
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
    curl -fsSL "$DOWNLOAD" --connect-timeout 20 --speed-limit 1 --speed-time 30 -o "$1/app.zip" || fail "The download failed. Nothing was changed."
    ditto -x -k "$1/app.zip" "$1" 2>/dev/null &&
        codesign --verify --deep --strict -R="identifier \"$ID\" and certificate leaf = H\"$CERTIFICATE\"" "$1/$NAME.app" 2>/dev/null ||
        fail "The download is damaged or not signed by the maker of $NAME. Nothing was changed."
}

# GitHub leads to the page of the newest release, and that address ends in its version.
newest_version() {
    local page
    page="$(curl -fsSLI --max-time 40 -o /dev/null -w '%{url_effective}' "$RELEASES/latest")" || fail "GitHub did not answer. Check the internet connection."
    [[ "${page##*/}" =~ '^v[0-9]+(\.[0-9]+)*$' ]] || fail "GitHub did not name the newest version."
    print -r -- "${page##*/v}"
}

version_of() {
    plutil -extract CFBundleShortVersionString raw "$1/Contents/Info.plist"
}

# usage: is_newer <version> <app>
is_newer() {
    ! is-at-least "$1" "$(version_of "$2")"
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
    cp install.sh "$app/Contents/Resources/"

    local warnings=(-arch arm64 -fobjc-arc -Wall -Wextra -Werror -O2 "-mmacosx-version-min=$MIN_MACOS")
    clang $warnings src/ddc.m -framework Foundation -framework IOKit -o "$tools/ddc"
    clang $warnings src/volume-keys.m -framework AppKit -framework ApplicationServices -framework CoreAudio -framework IOKit -o "$tools/volume-keys"
    clang $warnings src/mouse.m -framework AppKit -framework ApplicationServices -framework IOKit -o "$tools/mouse"
    clang $warnings -c src/engine.m -o build/engine.o
    clang $warnings -c src/sound.m -o build/sound.o
    swiftc -O -swift-version 5 -parse-as-library -target "arm64-apple-macos$MIN_MACOS" -import-objc-header src/sound.h \
        src/app.swift src/window.swift src/sound.swift src/mouse.swift src/keyboard.swift src/updates.swift build/engine.o build/sound.o \
        -framework AppKit -framework CoreAudio -framework IOKit -o "$tools/$NAME"

    clang $warnings src/mkicon.m -framework AppKit -o build/mkicon
    build/mkicon build/AppIcon.iconset
    iconutil -c icns build/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"

    local identity="${SIGN_IDENTITY:--}"
    codesign --force --sign "$identity" "$tools/ddc" "$tools/volume-keys" "$tools/mouse"
    codesign --force --sign "$identity" --identifier "$ID" "$app"
    codesign --verify --strict "$app"
    echo "built $app"
}

# usage: stop_app <login agent> <program>. Asked to stop, the app first puts every screen back, which takes a few seconds.
# -i, because the first version was Monivox.app: for most disks the same folder in other letters.
stop_app() {
    launchctl bootout "gui/$(id -u)/$1" 2>/dev/null || true
    # During an update the program is the one that called this, and only -a includes callers.
    pkill -TERM -aif "^$2" || true
    local tries=100
    while pgrep -qaif "^$2" && (( tries-- > 0 )); do
        sleep 0.1
    done
    pkill -KILL -aif "^$2" || true
}

# After stop_app: taking the permission from a running key listener can freeze all input.
# Before an app is deleted: macOS finds the permission only while an app with this ID exists.
reset_permission() {
    tccutil reset Accessibility "$ID" >/dev/null 2>&1 || true
    tccutil reset ListenEvent "$ID" >/dev/null 2>&1 || true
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

# macOS refuses a login item that was switched off in System Settings. Then the app at least runs now.
start_app() {
    local reason
    if reason="$(launchctl bootstrap "gui/$(id -u)" "$AGENTS/$ID.plist" 2>&1)"; then
        return
    fi
    print -u2 "macOS refused the login item, so $NAME starts only now. Look in System Settings > General > Login Items. ($reason)"
    open -g "$APP" --args --background
}

# Asked too early, macOS would start a second copy, which leaves without a window.
open_window() {
    local tries=50 reason
    until [[ -n "$(lsappinfo find "executablepath=$APP/Contents/MacOS/$NAME")" ]] || (( tries-- == 0 )); do
        sleep 0.1
    done
    # On a slow Mac the app is known a while before it can answer, and until then macOS refuses.
    tries=50
    until reason="$(open "$APP" 2>&1)"; do
        (( tries-- > 0 )) || { print -u2 "macOS did not open the window. ($reason)"; return; }
        sleep 0.1
    done
}

# usage: install_app <new app> [quietly]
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
    # The old app ends here, so no failure may end this script before an app runs again.
    set +e
    stop_app "$ID" "$APP/Contents/MacOS/$NAME"
    remove_displaymatch
    if [[ -n "$new_signature" ]]; then
        reset_permission
        echo "New signature: if you use the volume keys or the thumb button, switch on $NAME in Privacy & Security settings again."
    fi
    # Moved aside, not deleted, so a failure leaves a whole app. Moved in, not copied, so Spotlight shows one.
    local old="$1.old"
    if ! { { [[ ! -d "$before" ]] || mv "$before" "$old"; } && mv "$1" "$APP"; }; then
        [[ -d "$before" || ! -d "$old" ]] || mv "$old" "$before"
        # The app reads the last line when it starts.
        print -u2 "macOS did not let $APP be replaced. Look in System Settings > Privacy & Security > App Management."
        if [[ -d "$APP" ]]; then
            start_app 2>/dev/null
            [[ "${2:-}" == quietly ]] || open_window 2>/dev/null
        fi
        exit 1
    fi
    rm -rf "$old"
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
    start_app
    # The app works without its command line tool.
    { mkdir -p "${CLI_LINK:h}" && ln -sf "$APP/Contents/MacOS/volume-keys" "$CLI_LINK"; } || print -u2 "Could not create $CLI_LINK, so the command line tool is missing."
    [[ "${2:-}" == quietly ]] || open_window
    echo "Installed and started. Open $NAME from Spotlight or its two screens in the menu bar. Log: $LOG"
}

# usage: update_app <this app> <empty folder> [quietly]. The new version replaces the old one itself, so every release can change how.
update_app() {
    [[ "$1" -ef "$APP" ]] || fail "$NAME can update itself only as $APP. Quit it, move it there, then open it again."
    local version
    version="$(newest_version)"
    if ! is_newer "$version" "$1"; then
        echo "$NAME $(version_of "$1") is the newest version."
        return
    fi
    download_app "$2"
    [[ -d "$1" ]] || fail "$NAME was removed. Nothing was changed."
    # What arrived counts, not what was announced.
    is_newer "$(version_of "$2/$NAME.app")" "$1" || fail "The download is not newer. Nothing was changed."
    # The app waits for this word: whoever ends it from now on is the installer.
    echo "Installing $NAME…"
    /bin/zsh -f "$2/$NAME.app/Contents/Resources/install.sh" install "${3:-}"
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
    local usage="usage: ./install.sh [install|build|uninstall]"
    local task="${1:-install}"
    # As one line from the web there is no file, and what lies in the current folder is not ours.
    local folder=/nowhere
    if [[ "${ZSH_ARGZERO:t}" == install.sh ]]; then
        folder="${ZSH_ARGZERO:A:h}"
    fi
    # The app that this file is a part of.
    local inside=""
    if [[ "$folder" == */"$NAME.app/Contents/Resources" ]]; then
        inside="${folder:h:h}"
    fi
    case "$task" in
        install|build) ;;
        look|update) [[ -n "$inside" ]] || fail "$usage" ;;
        uninstall) uninstall_app; return ;;
        *) fail "$usage" ;;
    esac
    check_mac

    if [[ -f "$folder/src/engine.m" ]]; then
        cd "$folder"
        check_build_tools
        build
        [[ "$task" == build ]] || install_app "build/$NAME.app"
        return
    fi
    [[ "$task" != build ]] || fail "To build without installing, clone the repository first."
    # A new version, called by the one it replaces.
    if [[ "$task" == install && -n "$inside" && ! "$inside" -ef "$APP" ]]; then
        install_app "$inside" "${2:-}"
        return
    fi
    if [[ "$task" == look ]]; then
        local version
        version="$(newest_version)"
        if is_newer "$version" "$inside"; then
            print -r -- "$version"
        fi
        return
    fi
    folder="$(mktemp -d)"
    # Without it, zsh skips the trap when a command fails inside a function.
    setopt posix_traps
    trap "rm -rf '$folder'" EXIT
    if [[ "$task" == update ]]; then
        update_app "$inside" "$folder" "${2:-}"
        return
    fi
    download_app "$folder"
    install_app "$folder/$NAME.app"
}

main "$@"
