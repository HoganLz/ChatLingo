#!/usr/bin/env bash
set -euo pipefail

# Creates a persistent self-signed Code Signing certificate ("ChatLingo Local Dev")
# in the current user's login keychain so macOS TCC Accessibility permission survives rebuilds.
#
# Safety:
#   - Does NOT create or impersonate an Apple Developer ID certificate.
#   - Does NOT delete any existing certificates in the user's keychain.
#   - Only for local development builds; never used for official notarized releases.

CERT_NAME="${LOCAL_SIGN_IDENTITY:-ChatLingo Local Dev}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

echo "=================================================="
echo "ChatLingo Local Code Signing Certificate Setup"
echo "=================================================="

if security find-certificate -c "$CERT_NAME" "$KEYCHAIN" >/dev/null 2>&1; then
  echo "Certificate '$CERT_NAME' already exists in $KEYCHAIN."
  security find-certificate -c "$CERT_NAME" -Z "$KEYCHAIN" | grep -E "SHA-256|SHA-1|alis" || true
  security find-identity -p codesigning "$KEYCHAIN" | grep -F "$CERT_NAME" || true
  exit 0
fi

TMP_DIR="$(mktemp -d /tmp/chatlingo-cert.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat << EOF > "$TMP_DIR/cert.cnf"
[ req ]
default_bits       = 2048
distinguished_name = req_dn
x509_extensions    = v3_codesign
prompt             = no

[ req_dn ]
CN = $CERT_NAME
O  = ChatLingo Local Development

[ v3_codesign ]
basicConstraints = critical, CA:false
keyUsage         = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

echo "==> Generating 2048-bit RSA self-signed Code Signing certificate '$CERT_NAME'..."
openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TMP_DIR/key.pem" \
  -out "$TMP_DIR/cert.pem" \
  -days 3650 \
  -config "$TMP_DIR/cert.cnf" 2>/dev/null

SHA256_FP="$(openssl x509 -in "$TMP_DIR/cert.pem" -noout -fingerprint -sha256)"
echo "==> Generated certificate: $SHA256_FP"

P12_PASS="$(openssl rand -hex 16)"
if ! openssl pkcs12 -export -legacy \
  -out "$TMP_DIR/cert.p12" \
  -inkey "$TMP_DIR/key.pem" \
  -in "$TMP_DIR/cert.pem" \
  -name "$CERT_NAME" \
  -passout "pass:$P12_PASS" 2>/dev/null; then
  openssl pkcs12 -export \
    -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1 \
    -out "$TMP_DIR/cert.p12" \
    -inkey "$TMP_DIR/key.pem" \
    -in "$TMP_DIR/cert.pem" \
    -name "$CERT_NAME" \
    -passout "pass:$P12_PASS"
fi

echo "==> Importing certificate and private key into $KEYCHAIN ..."
security import "$TMP_DIR/cert.p12" \
  -k "$KEYCHAIN" \
  -P "$P12_PASS" \
  -T /usr/bin/codesign \
  -T /usr/bin/security

echo "==> Marking certificate trusted for Code Signing in user trust settings (if permitted)..."
if security add-trusted-cert -p codeSign -k "$KEYCHAIN" "$TMP_DIR/cert.pem" 2>/dev/null; then
  echo "  Trust setting applied for Code Signing."
else
  echo "  NOTE: Non-interactive trust update was not permitted by macOS."
  echo "  codesign can still sign using the imported identity; if Keychain Access shows 'untrusted',"
  echo "  open Keychain Access -> login -> '$CERT_NAME' -> Trust -> Code Signing -> Always Trust."
fi

echo ""
echo "==> Verifying signing identities:"
security find-identity -v -p codesigning "$KEYCHAIN" || true
echo ""
echo "==> All code-signing identities (including untrusted self-signed):"
security find-identity -p codesigning "$KEYCHAIN" | grep -F "$CERT_NAME" || true
echo ""
echo "==> Certificate SHA-256 fingerprint:"
security find-certificate -c "$CERT_NAME" -Z "$KEYCHAIN" | grep -E "SHA-256|SHA-1" || true
