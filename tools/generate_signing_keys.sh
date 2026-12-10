#!/bin/bash
# Creates a signing key and an offline backup key, and writes their PUBLIC keys
# into storefront_catalog_trust.lua. Run once per catalog, on your own machine:
#
#   wsl bash tools/generate_signing_keys.sh          # plugin/patch catalog
#   wsl bash tools/generate_signing_keys.sh fonts    # fonts catalog
#
# Needs OpenSSL 3.5+. The private keys are saved outside the repository.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
TRUST="$REPO/storefront.koplugin/storefront_catalog_trust.lua"
KIND="${1:-catalog}"
OUT="${2:-$HOME/storefront-keys}"

case "$KIND" in
    catalog) ID=sf-2026;       REPO_NAME=storefront.koplugin ;;
    fonts)   ID=sf-fonts-2026; REPO_NAME=storefront-fonts ;;
    *) echo "Usage: $0 [catalog|fonts]" >&2; exit 1 ;;
esac
MAIN="${ID}a"
BACKUP="${ID}b-backup"

if [ -e "$OUT/$MAIN.pem" ] || [ -e "$OUT/$BACKUP.pem" ]; then
    echo "Keys already exist in $OUT. Not overwriting them." >&2
    exit 1
fi

umask 077
mkdir -p "$OUT"

public_hex() {
    # An SLH-DSA-SHA2-128s public key is the last 32 bytes of its DER encoding.
    openssl pkey -in "$1" -pubout -outform DER | tail -c 32 | od -An -tx1 | tr -d ' \n'
}

for name in "$MAIN" "$BACKUP"; do
    openssl genpkey -algorithm SLH-DSA-SHA2-128s -out "$OUT/$name.pem"
done

A="$(public_hex "$OUT/$MAIN.pem")"
B="$(public_hex "$OUT/$BACKUP.pem")"

sed -i -E "s|^(    \[\"${ID}a\"\] = )\"[^\"]*\"|\1\"$A\"|; s|^(    \[\"${ID}b\"\] = )\"[^\"]*\"|\1\"$B\"|" "$TRUST"

if ! grep -q "$A" "$TRUST" || ! grep -q "$B" "$TRUST"; then
    echo "Could not write the public keys into $TRUST" >&2
    exit 1
fi

cat <<EOF

Done. Public keys written to storefront_catalog_trust.lua (commit that change).

Private keys are in: $OUT
  $MAIN.pem  -> paste its contents into the GitHub secret CATALOG_SIGNING_KEY
  $BACKUP.pem  -> NEVER upload this one. It is for replacing the first key.

Next, in the $REPO_NAME repository on GitHub:
  1. Settings > Environments > New environment: catalog-signing
  2. Under "Deployment branches and tags", allow only: main
  3. Add environment secret CATALOG_SIGNING_KEY = full contents of $MAIN.pem
  4. Save BOTH .pem files in your password manager, then delete them from $OUT
EOF
