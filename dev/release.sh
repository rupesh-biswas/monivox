#!/bin/zsh
# Builds the app, signs it with a certificate, so macOS keeps its permission across updates, and zips it into build/.
# usage: P12_PASSWORD=... dev/release.sh <certificate.p12>
set -euo pipefail
: "${P12_PASSWORD:?is not set}"
p12="${1:A}"
cd "${0:A:h:h}"
name="$(plutil -extract CFBundleName raw src/Info.plist)"
zip="build/$(sed -n 's/^SLUG=//p' install.sh).zip"

work="$(mktemp -d)"
keychain="$work/release.keychain-db"
searched=(${(Q)${(z)"$(security list-keychains -d user)"}})
cleanup() {
    security list-keychains -d user -s $searched
    security delete-keychain "$keychain" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT

# A throwaway keychain. codesign finds the key only while it is in the search list.
password="$(/usr/bin/openssl rand -hex 16)"
security create-keychain -p "$password" "$keychain"
security unlock-keychain -p "$password" "$keychain"
security list-keychains -d user -s "$keychain" $searched
security import "$p12" -k "$keychain" -P "$P12_PASSWORD" -T /usr/bin/codesign >/dev/null
# Without this macOS asks for the keychain password in a window.
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" >/dev/null
identity="$(security find-identity -p codesigning "$keychain" | awk '/ 1\) / { print $2; exit }')"
[[ -n "$identity" ]] || { print -u2 "No signing key in $p12"; exit 1; }

SIGN_IDENTITY="$identity" ./install.sh build
ditto -c -k --norsrc --noextattr --keepParent "build/$name.app" "$zip"
echo "signed $zip with $identity"
