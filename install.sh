#!/bin/zsh
# Monivox installer.
#   ./install.sh            build, install to ~/Applications, start at login
#   ./install.sh build      build only (build/Monivox.app)
#   ./install.sh uninstall  stop, remove app, agent and permission entry
#   ./install.sh make-cert  create a local signing certificate so rebuilds keep the Accessibility permission
# Signs with "Monivox Local Signing" when that certificate exists, else ad-hoc; SIGN_IDENTITY overrides.
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME=Monivox
BUNDLE_ID=io.github.rupesh-biswas.monivox
APP_DIR="$HOME/Applications/$APP_NAME.app"
AGENT="$HOME/Library/LaunchAgents/$BUNDLE_ID.plist"
LOG="$HOME/Library/Logs/monivox.log"
CLI_LINK="$HOME/.local/bin/monivox"
PROMPT_MARKER="$HOME/Library/Caches/$BUNDLE_ID.prompted"
CERT_NAME="Monivox Local Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

default_identity() {
    if security find-certificate -c "$CERT_NAME" "$KEYCHAIN" >/dev/null 2>&1; then
        printf "%s\n" "$CERT_NAME"
    else
        printf "%s\n" "-"
    fi
}
SIGN_IDENTITY="${SIGN_IDENTITY:-$(default_identity)}"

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
    pass="$(openssl rand -hex 16)"
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$CERT_NAME" \
        -addext "basicConstraints=critical,CA:false" \
        -addext "keyUsage=critical,digitalSignature" \
        -addext "extendedKeyUsage=critical,codeSigning" \
        -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
    openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" -out "$work/id.p12" -passout "pass:$pass"
    security import "$work/id.p12" -k "$KEYCHAIN" -P "$pass" -T /usr/bin/codesign >/dev/null
    echo "Created \"$CERT_NAME\" in the login keychain. Run ./install.sh to sign with it."
}

# The designated requirement is what macOS ties the permission to; empty when nothing is installed.
designated_requirement() {
    codesign -d -r- "$1" 2>&1 | sed -n 's/^designated => //p'
}

build() {
    local app="build/$APP_NAME.app"
    rm -rf build
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" build/AppIcon.iconset
    cp Info.plist "$app/Contents/Info.plist"

    clang -fobjc-arc -Wall -Wextra -Werror -O2 monivox.m \
        -framework IOKit -framework CoreFoundation -framework AppKit \
        -framework ApplicationServices -framework CoreAudio \
        -o "$app/Contents/MacOS/monivox"

    clang -fobjc-arc -Wall -Wextra -Werror -O2 mkicon.m -framework AppKit -o build/mkicon
    build/mkicon build/icon1024.png
    for px in 16 32 128 256 512; do
        sips -z $px $px build/icon1024.png --out "build/AppIcon.iconset/icon_${px}x${px}.png" >/dev/null
        sips -z $((px * 2)) $((px * 2)) build/icon1024.png --out "build/AppIcon.iconset/icon_${px}x${px}@2x.png" >/dev/null
    done
    iconutil -c icns build/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"

    codesign --force --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$app"
    codesign --verify --strict "$app"
    echo "built $app"
}

stop_agent() {
    launchctl bootout "gui/$(id -u)/$BUNDLE_ID" 2>/dev/null || true
}

install_app() {
    build
    stop_agent
    # A new identity (any ad-hoc rebuild, or a signing change) voids the old grant; clear it so the new one prompts cleanly.
    local old_requirement=""
    if [[ -d "$APP_DIR" ]]; then
        old_requirement="$(designated_requirement "$APP_DIR")"
    fi
    local new_requirement
    new_requirement="$(designated_requirement "build/$APP_NAME.app")"
    if [[ -d "$APP_DIR" && "$old_requirement" != "$new_requirement" ]]; then
        tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true
        echo "Signing identity changed: turn Monivox on again in Accessibility."
    fi
    mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents" "$(dirname "$CLI_LINK")"
    rm -f "$PROMPT_MARKER"
    rm -rf "$APP_DIR"
    ditto "build/$APP_NAME.app" "$APP_DIR"
    ln -sf "$APP_DIR/Contents/MacOS/monivox" "$CLI_LINK"

    cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$BUNDLE_ID</string>
    <key>ProgramArguments</key>
    <array><string>$APP_DIR/Contents/MacOS/monivox</string><string>--keys</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ProcessType</key><string>Interactive</string>
    <key>StandardOutPath</key><string>$LOG</string>
    <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
PLIST
    launchctl bootstrap "gui/$(id -u)" "$AGENT"

    echo "Installed $APP_DIR and started it."
    echo "Turn on Monivox in System Settings > Privacy & Security > Accessibility; the volume keys work right after."
    echo "Command line: monivox (needs $(dirname "$CLI_LINK") on PATH). Log: $LOG"
}

uninstall_app() {
    stop_agent
    rm -f "$AGENT" "$CLI_LINK" "$PROMPT_MARKER"
    rm -rf "$APP_DIR"
    tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true
    echo "Removed Monivox."
}

case "${1:-install}" in
    build) build ;;
    install) install_app ;;
    uninstall) uninstall_app ;;
    make-cert) make_cert ;;
    *) echo "usage: ./install.sh [install|build|uninstall|make-cert]" >&2; exit 2 ;;
esac
