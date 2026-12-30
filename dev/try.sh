#!/bin/zsh
# Installs, updates and removes the app that dev/release.sh built, the way a user would.
# usage: dev/try.sh [SHA-1 of its certificate]   Without it, only the release certificate passes.
set -euo pipefail
fail() {
    print -u2 "FAILED: $1"
    exit 1
}
# It replaces the installed app and its permission.
[[ "${GITHUB_ACTIONS:-}" == true ]] || fail "this runs on GitHub's throwaway Macs only"
cd "${0:A:h:h}"
name="$(plutil -extract CFBundleName raw src/Info.plist)"
id="$(plutil -extract CFBundleIdentifier raw src/Info.plist)"
slug="$(sed -n 's/^SLUG=//p' install.sh)"
app="$HOME/Applications/$name.app"

# The same installer, but its download is the file that was just built.
installer="$(sed "s|^DOWNLOAD=.*|DOWNLOAD='file://$PWD/build/$slug.zip'|" install.sh)"
if [[ -n "${1:-}" ]]; then
    /bin/zsh -c "$installer" && fail "an app signed by a stranger was installed"
    installer="$(sed "s|^CERTIFICATE=.*|CERTIFICATE=$1|" <<< "$installer")"
fi
# Users have no build tools, so using one is an error here.
export DEVELOPER_DIR=/nowhere

/bin/zsh -c "$installer"
sleep 5
launchctl print "gui/$(id -u)/$id" | grep "state = running" || fail "the app does not run"
[[ "$(lsappinfo info -only ApplicationType "$(lsappinfo find "executablepath=$app/Contents/MacOS/$name")")" == *Foreground* ]] || fail "its window did not open"
"$app/Contents/MacOS/$name" selfcheck
"$app/Contents/MacOS/mouse" --selfcheck
"$HOME/.local/bin/$slug" --help

update="$(/bin/zsh -c "$installer")"
print -r -- "$update"
[[ "$update" != *"New signature"* ]] || fail "an update loses the permission"

/bin/zsh -c "$installer" - uninstall
[[ ! -e "$app" ]] || fail "the app is still there"
echo "Installed, updated and removed."
