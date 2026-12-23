#!/bin/zsh
# Lets the installed app update itself: to a made-up 99.0.0 from a small web server, then from 0.0.1 to the newest release on GitHub.
# usage: P12_PASSWORD=... dev/try-update.sh <certificate.p12> <its SHA-1>
set -euo pipefail
p12="${1:A}"
cd "${0:A:h:h}"
name="$(plutil -extract CFBundleName raw src/Info.plist)"
id="$(plutil -extract CFBundleIdentifier raw src/Info.plist)"
slug="$(sed -n 's/^SLUG=//p' install.sh)"
app="$HOME/Applications/$name.app"
words="$(getconf DARWIN_USER_TEMP_DIR)$id.txt"
fail() {
    print -u2 "FAILED: $1"
    cat "$words" "$HOME/Library/Logs/$name.log" >&2 || true
    exit 1
}
# It replaces the installed app and its permission.
[[ "${GITHUB_ACTIONS:-}" == true ]] || fail "this runs on GitHub's throwaway Macs only"

work="$(mktemp -d)"
trap "kill %1; rm -rf '$work'" EXIT
mkdir -p "$work/web/latest/download" "$work/web/tag"
touch "$work/web/tag/v99.0.0"
now="$(plutil -extract CFBundleShortVersionString raw src/Info.plist)"
for version in "$now" 99.0.0 0.0.1; do
    mkdir "$work/$version"
    cp -R install.sh src dev "$work/$version"
    plutil -replace CFBundleShortVersionString -string "$version" "$work/$version/src/Info.plist"
    # 0.0.1 goes on asking GitHub, and for the release certificate.
    [[ "$version" == 0.0.1 ]] || sed -i '' -e "s|^RELEASES=.*|RELEASES=http://127.0.0.1:20080|" -e "s|^CERTIFICATE=.*|CERTIFICATE=$2|" "$work/$version/install.sh"
done
# On a slow Mac macOS lists an app a while before the app can answer. Here that always takes a second.
sed -i '' 's/^    func applicationDidFinishLaunching/    func applicationWillFinishLaunching(_: Notification) { sleep(1) }; &/' "$work/99.0.0/src/app.swift"
grep -q "sleep(1) }; " "$work/99.0.0/src/app.swift" || fail "the new version would not start slowly"
for version in "$now" 99.0.0 0.0.1; do
    "$work/$version/dev/release.sh" "$p12"
done

cat > "$work/server.py" <<'PY'
import http.server, sys

class Releases(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *arguments):
        super().__init__(*arguments, directory=sys.argv[1])

    def do_HEAD(self):
        if self.path != "/latest":
            return super().do_HEAD()
        self.send_response(302)
        self.send_header("Location", "/tag/v99.0.0")
        self.end_headers()

http.server.HTTPServer(("127.0.0.1", 20080), Releases).serve_forever()
PY
python3 "$work/server.py" "$work/web" &
curl -fsSI --retry 10 --retry-connrefused -o /dev/null http://127.0.0.1:20080/latest

installer="$(cat "$work/$now/install.sh")"
# usage: updates <installed version> <version that it must become>
updates() {
    cp "$work/$1/build/$slug.zip" "$work/web/latest/download/"
    /bin/zsh -c "$installer"
    sleep 5
    [[ ! -d "$work/$2" ]] || cp "$work/$2/build/$slug.zip" "$work/web/latest/download/"
    rm -f "$words"
    "$app/Contents/MacOS/$name" update
    # The last line of the installer, after it asked for the window.
    local tries=60
    until grep -qs "^Installed and started" "$words"; do
        (( tries-- > 0 )) || fail "version $1 did not update itself"
        sleep 1
    done
    [[ "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" == "$2" ]] || fail "version $2 is not there"
    sleep 5
    launchctl print "gui/$(id -u)/$id" | grep "state = running" || fail "version $2 does not run"
    [[ "$(lsappinfo info -only ApplicationType "$(lsappinfo find "executablepath=$app/Contents/MacOS/$name")")" == *Foreground* ]] || fail "the window of version $2 is not open"

    # Its window now says that it was updated, and even so it must end when asked.
    SECONDS=0
    /bin/zsh -c "$installer" - uninstall
    (( SECONDS < 8 )) || fail "version $2 had to be killed"
    echo "Version $1 updated itself to $2."
}

updates "$now" 99.0.0
newest="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$GITHUB_REPOSITORY/releases/latest")"
updates 0.0.1 "${newest##*/v}"
