#!/bin/bash
# Creates the catalog signing key and an offline backup key, and writes their
# PUBLIC keys into storefront_catalog_trust.lua. Run once, on your own machine:
#
#   wsl bash tools/generate_signing_keys.sh
#
# Needs OpenSSL 3.5+. The private keys are saved outside the repository.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
TRUST="$REPO/storefront.koplugin/storefront_catalog_trust.lua"
OUT="${1:-$HOME/storefront-keys}"

if [ -e "$OUT/sf-2026a.pem" ] || [ -e "$OUT/sf-2026b-backup.pem" ]; then
    echo "Keys already exist in $OUT. Not overwriting them." >&2
    exit 1
fi

umask 077
mkdir -p "$OUT"

public_hex() {
    # An SLH-DSA-SHA2-128s public key is the last 32 bytes of its DER encoding.
    openssl pkey -in "$1" -pubout -outform DER | tail -c 32 | od -An -tx1 | tr -d ' \n'
}

for name in sf-2026a sf-2026b-backup; do
    openssl genpkey -algorithm SLH-DSA-SHA2-128s -out "$OUT/$name.pem"
done

A="$(public_hex "$OUT/sf-2026a.pem")"
B="$(public_hex "$OUT/sf-2026b-backup.pem")"

sed -i -E "s|^(    \[\"sf-2026a\"\] = )\"[^\"]*\"|\1\"$A\"|; s|^(    \[\"sf-2026b\"\] = )\"[^\"]*\"|\1\"$B\"|" "$TRUST"

if ! grep -q "$A" "$TRUST" || ! grep -q "$B" "$TRUST"; then
    echo "Could not write the public keys into $TRUST" >&2
    exit 1
fi

cat <<EOF

Done. Public keys written to storefront_catalog_trust.lua (commit that change).

Private keys are in: $OUT
  sf-2026a.pem         -> paste its contents into the GitHub secret CATALOG_SIGNING_KEY
  sf-2026b-backup.pem  -> NEVER upload this one. It is for replacing the first key.

Next:
  1. GitHub > Settings > Environments > New environment: catalog-signing
  2. Under "Deployment branches and tags", allow only: main
  3. Add environment secret CATALOG_SIGNING_KEY = full contents of sf-2026a.pem
  4. Save BOTH .pem files in your password manager, then delete $OUT
EOF
