#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Generate self-signed Root CA, per-node certs (mTLS + HTTPS), and admin cert
# for OpenSearch Stage 2 security + securityadmin.sh.
#
# Compatible with OpenSSL 1.1.1 (RHEL 8) and OpenSSL 3.x (Windows Git Bash/WSL).
# Output files are written into this certs/ directory.
#
# Note for RHEL 8 VMs: tighten key permissions after generation:
#   chmod 600 *-key.pem && chown opensearch:opensearch *.pem
# ---------------------------------------------------------------------------
set -euo pipefail

# Prevent Git Bash (MSYS2) from rewriting "/C=US/..." subjects into Windows paths,
# and ignore any stray host OPENSSL_CONF pointing to a missing file.
export MSYS_NO_PATHCONV=1
unset OPENSSL_CONF

CERT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$CERT_DIR"

DAYS_CA=3650
DAYS_CERT=825

echo "==> Generating Root CA..."
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out root-ca-key.pem

cat > root-ca.cnf <<'EOF'
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no

[dn]
C  = US
O  = OpenSearchLab
OU = CA
CN = opensearch-lab-root-ca

[v3_ca]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
EOF

openssl req -new -x509 -sha256 \
  -key root-ca-key.pem \
  -config root-ca.cnf \
  -days "$DAYS_CA" \
  -out root-ca.pem

# Generate one certificate per OpenSearch node (used for both transport mTLS and HTTPS).
# EKU includes both serverAuth and clientAuth so nodes can authenticate each other on :9300.
# SANs include the node name (for inter-node/HAProxy checks) plus haproxy & localhost.
for NODE in os-dc1 os-dc2 os-dr1; do
  echo "==> Generating node certificate for ${NODE}..."
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "${NODE}-key.pem"

  cat > "${NODE}.cnf" <<EOF
[req]
distinguished_name = dn
prompt = no

[dn]
C  = US
O  = OpenSearchLab
OU = Cluster
CN = ${NODE}

[v3_ext]
basicConstraints = CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth, clientAuth
subjectAltName = DNS:${NODE}, DNS:haproxy, DNS:localhost, IP:127.0.0.1
EOF

  openssl req -new \
    -key "${NODE}-key.pem" \
    -config "${NODE}.cnf" \
    -out "${NODE}.csr"

  openssl x509 -req -sha256 \
    -in "${NODE}.csr" \
    -CA root-ca.pem \
    -CAkey root-ca-key.pem \
    -CAcreateserial \
    -days "$DAYS_CERT" \
    -extfile "${NODE}.cnf" \
    -extensions v3_ext \
    -out "${NODE}.pem"

  rm -f "${NODE}.csr" "${NODE}.cnf"
done

# Generate super-admin client certificate for securityadmin.sh and optional HTTP mTLS.
# Uses OU=Admin so its DN never overlaps with plugins.security.nodes_dn (OU=Cluster).
echo "==> Generating admin client certificate..."
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out admin-key.pem

cat > admin.cnf <<'EOF'
[req]
distinguished_name = dn
prompt = no

[dn]
C  = US
O  = OpenSearchLab
OU = Admin
CN = admin

[v3_ext]
basicConstraints = CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = clientAuth
EOF

openssl req -new \
  -key admin-key.pem \
  -config admin.cnf \
  -out admin.csr

openssl x509 -req -sha256 \
  -in admin.csr \
  -CA root-ca.pem \
  -CAkey root-ca-key.pem \
  -CAcreateserial \
  -days "$DAYS_CERT" \
  -extfile admin.cnf \
  -extensions v3_ext \
  -out admin.pem

rm -f admin.csr admin.cnf root-ca.cnf root-ca.srl

# Ensure certs/keys are readable inside non-root Docker containers (uid 1000 / uid 99).
chmod 644 ./*.pem

echo "==> Done! Generated certificates in ${CERT_DIR}:"
ls -1 ./*.pem
