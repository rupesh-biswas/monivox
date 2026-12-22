#!/bin/zsh
# Desklevel installer. Works on its own, then it downloads the source first, or from a clone:
#   ./install.sh            build, install to ~/Applications, start now and at every login
#   ./install.sh build      build only (build/Desklevel.app)
#   ./install.sh uninstall  put brightness and color back, stop and remove
#   ./install.sh make-cert  create a local signing certificate, so updates keep the Accessibility permission
set -euo pipefail

NAME=Desklevel
# The ID of Monivox, which became this app, so macOS sees an update.
ID=io.github.rupesh-biswas.monivox
OLD_ID=io.github.rupesh-biswas.displaymatch
SOURCE="https://github.com/rupesh-biswas/monivox/archive/refs/heads/${BRANCH:-main}.tar.gz"
# From here on macOS offers Command Line Tools with this SDK.
MIN_MACOS=26.2
MIN_SDK=26
APP="$HOME/Applications/$NAME.app"
AGENTS="$HOME/Library/LaunchAgents"
LOG="$HOME/Library/Logs/$NAME.log"
DATA="$HOME/Library/Application Support/$NAME"
CLI_LINK="$HOME/.local/bin/desklevel"
CERT_NAME="Monivox Local Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

fail() {
    print -u2 "$1"
    exit 1
}

run_from_github() {
    [[ "$1" == install ]] || fail "To build without installing, clone the repository first."
    local folder
    folder="$(mktemp -d)"
    trap "rm -rf '$folder'" EXIT
    echo "Downloading $NAME…"
    curl -fsSL "$SOURCE" | tar -xz -C "$folder" --strip-components 1
    "$folder/install.sh" "$1"
}

check_mac() {
    autoload -Uz is-at-least
    [[ "$(sysctl -n hw.optional.arm64 2>/dev/null)" == 1 ]] || fail "$NAME needs a Mac with Apple silicon."
    is-at-least "$MIN_MACOS" "$(sw_vers -productVersion)" || fail "$NAME needs macOS $MIN_MACOS or later."
    if ! xcode-select -p >/dev/null 2>&1; then
        xcode-select --install >/dev/null 2>&1 || true
        fail "$NAME is built on your Mac with Apple's Command Line Tools. Click Install in the window that opened, then run this again."
    fi
    is-at-least "$MIN_SDK" "$(xcrun --show-sdk-version)" || fail "Update the Command Line Tools in System Settings > General > Software Update, then run this again."
}

default_identity() {
    if security find-certificate -c "$CERT_NAME" "$KEYCHAIN" >/dev/null 2>&1; then
        printf "%s\n" "$CERT_NAME"
    else
        printf "%s\n" "-"
    fi
}

# Self-signed, code signing only, valid 10 years, kept in the login keychain; codesign alone may use the key.
make_cert() {
    if security find-certificate -c "$CERT_NAME" "$KEYCHAIN" >/dev/null 2>&1; then
        echo "\"$CERT_NAME\" already exists."
        return
    fi
    local work
    work="$(mktemp -d)"
    # double quotes expand $work now; the trap runs after this function's locals are gone
    trap "rm -rf '$work'" EXIT
    local pass
    pass="$(/usr/bin/openssl rand -hex 16)"
    /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$CERT_NAME" \
        -addext "basicConstraints=critical,CA:false" \
        -addext "keyUsage=critical,digitalSignature" \
        -addext "extendedKeyUsage=critical,codeSigning" \
        -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
    /usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" -out "$work/id.p12" -passout "pass:$pass"
    security import "$work/id.p12" -k "$KEYCHAIN" -P "$pass" -T /usr/bin/codesign >/dev/null
    echo "Created \"$CERT_NAME\" in the login keychain. Run ./install.sh to sign with it."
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

    local identity="${SIGN_IDENTITY:-$(default_identity)}"
    codesign --force --sign "$identity" "$tools/ddc" "$tools/volume-keys"
    codesign --force --sign "$identity" --identifier "$ID" "$app"
    codesign --verify --strict "$app"
    echo "built $app"
}

# usage: stop_app <login agent> <program>. Asked to stop, the app first puts every screen back, which takes a few seconds.
stop_app() {
    launchctl bootout "gui/$(id -u)/$1" 2>/dev/null || true
    pkill -TERM -f "$2" || true
    local tries=100
    while pgrep -qf "$2" && (( tries-- > 0 )); do
        sleep 0.1
    done
    pkill -KILL -f "$2" || true
}

stop_all() {
    stop_app "$ID" "$HOME/Applications/Monivox.app/Contents/MacOS/monivox"
    stop_app "$OLD_ID" "$HOME/Applications/Display Match.app/Contents/MacOS/DisplayMatch"
    stop_app "$ID" "$APP/Contents/MacOS/$NAME"
}

# After stop_all: taking the permission from a running key listener can freeze all input.
# Before an app is deleted: macOS finds the permission only while an app with this ID exists.
reset_permission() {
    tccutil reset Accessibility "$ID" >/dev/null 2>&1 || true
}

# Monivox and Display Match became this app, and the match that Display Match saved moves along.
remove_old_apps() {
    rm -rf "$HOME/Applications/Monivox.app" "$HOME/Applications/Display Match.app"
    rm -f "$AGENTS/$OLD_ID.plist"
    rm -f "$HOME/.local/bin/monivox" "$HOME/.local/bin/displaymatch" || true
    local match="$HOME/Library/Application Support/displaymatch"
    if [[ -d "$match" && ! -d "$DATA" ]]; then
        mv "$match" "$DATA"
    fi
}

install_app() {
    build
    mkdir -p "$HOME/Applications" "$AGENTS"
    [[ -w "$HOME/Applications" && -w "$AGENTS" ]] || fail "Cannot write to $HOME/Applications or $AGENTS. Nothing was changed."
    # macOS ties the permission to the signature. A new signature needs the switch turned on once more.
    local before="$HOME/Applications/Monivox.app"
    [[ -d "$APP" ]] && before="$APP"
    local new_signature=""
    if [[ -d "$before" && "$(designated_requirement "$before")" != "$(designated_requirement "build/$NAME.app")" ]]; then
        new_signature=1
    fi
    if [[ -d "$HOME/Applications/Monivox.app" ]]; then
        defaults write "$ID" volumeKeys -bool true
    fi
    stop_all
    if [[ -n "$new_signature" ]]; then
        reset_permission
        echo "New signature: if you use the volume keys, switch on $NAME in Accessibility settings again."
    fi
    remove_old_apps
    rm -rf "$APP"
    # Moved, not copied, so Spotlight shows one app.
    mv "build/$NAME.app" "$APP"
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
    stop_all
    reset_permission
    remove_old_apps
    rm -f "$AGENTS/$ID.plist"
    rm -f "$CLI_LINK" || true
    rm -rf "$APP"
    echo "Removed $NAME. Monitor Settings you changed stay on the monitor. Your saved values stay in $DATA."
    echo "If the lid was closed, switch auto-brightness and True Tone on again in System Settings > Displays."
}

main() {
    # As one line from the web there is no file, and sources in the current folder are not ours.
    local folder=""
    if [[ -f "$ZSH_ARGZERO" && "${ZSH_ARGZERO:t}" == install.sh ]]; then
        folder="${ZSH_ARGZERO:A:h}"
    fi
    local task="${1:-install}"
    case "$task" in
        install|build) check_mac ;;
        uninstall) uninstall_app; return ;;
        make-cert) make_cert; return ;;
        *) fail "usage: ./install.sh [install|build|uninstall|make-cert]" ;;
    esac
    if [[ ! -f "$folder/src/engine.m" ]]; then
        run_from_github "$task"
        return
    fi
    cd "$folder"
    if [[ "$task" == build ]]; then
        build
    else
        install_app
    fi
}

main "$@"
