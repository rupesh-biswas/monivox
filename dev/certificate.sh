#!/bin/zsh
# Makes a self-signed certificate for signing the app, valid 20 years, and prints its SHA-1.
# usage: P12_PASSWORD=... dev/certificate.sh <new file.p12>
set -euo pipefail
: "${P12_PASSWORD:?is not set}"
umask 077
work="$(mktemp -d)"
trap "rm -rf '$work'" EXIT
/usr/bin/openssl req -x509 -newkey rsa:3072 -nodes -days 7300 -subj "/CN=rupesh-biswas app releases" \
    -addext "basicConstraints=critical,CA:false" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=critical,codeSigning" \
    -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$work/key.pem" -in "$work/cert.pem" -out "$1" -passout env:P12_PASSWORD
/usr/bin/openssl x509 -in "$work/cert.pem" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g'
