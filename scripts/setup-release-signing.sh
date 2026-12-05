#!/bin/bash
# Creates the self-signed "Z407 Volume Release Signing" identity that CI signs builds with, and stores
# it as the repository secrets MACOS_SIGNING_P12 (base64 .p12) and MACOS_SIGNING_PASSWORD.
# Nothing is kept locally: the secrets are the only copy. Replacing the identity changes the release
# signature, so users have to re-grant Accessibility once.
#
# Usage: scripts/setup-release-signing.sh [--rotate] [owner/repo]   (repo defaults to the origin remote)
# Needs `gh` logged in with the repo scope.
set -euo pipefail
ROTATE=
[[ ${1:-} == --rotate ]] && { ROTATE=1; shift; }
REPO=${1:-$(git remote get-url origin | sed -E 's#^.*github\.com[:/]##; s#\.git$##')}
NAME="Z407 Volume Release Signing"   # must match SIGN_IDENTITY in .github/workflows/build.yml

# Explicit --repo throughout: in a fork, gh may otherwise resolve to the upstream repository.
EXISTING=$(gh secret list --repo "$REPO")
if [[ -z $ROTATE && $EXISTING == *MACOS_SIGNING_P12* ]]; then
    echo "$REPO already has MACOS_SIGNING_P12; rerun with --rotate to replace it." >&2
    exit 1
fi

D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
openssl req -x509 -newkey rsa:2048 -keyout "$D/key.pem" -out "$D/cert.pem" -days 3650 -nodes \
    -subj "/CN=$NAME" \
    -addext "extendedKeyUsage=critical,codeSigning" -addext "keyUsage=critical,digitalSignature" 2>/dev/null
export P12_PASSWORD; P12_PASSWORD=$(openssl rand -hex 24)
# Legacy algorithms, because `security import` rejects OpenSSL 3+'s defaults (see setup-signing.sh).
openssl pkcs12 -export -out "$D/id.p12" -inkey "$D/key.pem" -in "$D/cert.pem" -passout env:P12_PASSWORD \
    -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1

# Import it the way CI does before uploading, so a bad .p12 never reaches the secrets.
KC="$D/check.keychain-db"
security create-keychain -p check "$KC"
security unlock-keychain -p check "$KC"
security import "$D/id.p12" -k "$KC" -P "$P12_PASSWORD" -T /usr/bin/codesign >/dev/null
IDENTITIES=$(security find-identity -p codesigning "$KC")
[[ $IDENTITIES == *"\"$NAME\""* ]] || { echo "Import check failed" >&2; exit 1; }
security delete-keychain "$KC"

base64 -i "$D/id.p12" | gh secret set MACOS_SIGNING_P12 --repo "$REPO"
printf %s "$P12_PASSWORD" | gh secret set MACOS_SIGNING_PASSWORD --repo "$REPO"
# codesign's designated requirement names the certificate by this hash ("certificate leaf = H\"…\"").
echo "Set signing secrets on $REPO; certificate SHA-1:" \
    "$(openssl x509 -in "$D/cert.pem" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g' | tr A-F a-f)"
