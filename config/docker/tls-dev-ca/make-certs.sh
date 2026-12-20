#!/usr/bin/env bash
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information
# regarding copyright ownership. The ASF licenses this file
# to you under the Apache License, Version 2.0 (the
# "License"); you may not use this file except in compliance
# with the License. You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing,
# software distributed under the License is distributed on an
# "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
# KIND, either express or implied. See the License for the
# specific language governing permissions and limitations
# under the License.
#
# Private dev CA and server certificate for the Fineract API on :8443.
#
# The image bundles the stock Mifos keystore (CN=localhost, no subject
# alternative name, expired 2024-05-06), which no client can verify. This
# script makes a keystore that clients can verify once they trust the CA.
#
# Run it where the CA is kept, never on the Fineract host:
#   make-certs.sh ca     DIR        once: DIR/ca.key (private) and DIR/ca.crt (public)
#   make-certs.sh server DIR [IP]   DIR/fineract.p12 and DIR/fineract-tls.env for IP
#                                   (default 10.129.41.255, zaphira-fineract)
# Then install them with install-cert.sh on the Fineract host. The procedure,
# including what to do if ca.key is lost, is in BUILD_AND_DEPLOY.md under
# "TLS certificate clients can verify".
#
# DIR holds the CA's private key, so the script refuses a DIR that git could
# commit: one inside a work tree that git does not ignore.
set -euo pipefail
umask 077

CA_DAYS=3650
SERVER_DAYS=730

die() { echo "make-certs.sh: $*" >&2; exit 1; }

use_dir() {
  [[ -n ${1:-} ]] || die "DIR is required"
  mkdir -p "$1"
  if git -C "$1" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
     && ! git -C "$1" check-ignore -q ca.key; then
    die "$1 is in a git work tree and not ignored; ca.key there could be committed"
  fi
  cd "$1"
}

make_ca() {
  [[ -e ca.key ]] && die "$PWD/ca.key exists; refusing to overwrite it"
  # The CA can sign only for these names, so a client that trusts ca.crt is
  # not exposed for any other site, even if ca.key leaks.
  cat > ca.cnf <<'EOF'
[req]
distinguished_name = dn
prompt = no
x509_extensions = v3_ca
[dn]
CN = Zaphira Fineract Dev CA
[v3_ca]
basicConstraints = critical, CA:TRUE, pathlen:0
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
nameConstraints = critical, permitted;IP:10.0.0.0/255.0.0.0, permitted;IP:127.0.0.0/255.0.0.0, permitted;DNS:localhost, permitted;DNS:ec2.internal, permitted;DNS:zaphira-fineract, permitted;DNS:fineract-server
EOF
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out ca.key
  openssl req -x509 -new -key ca.key -sha256 -days "$CA_DAYS" -config ca.cnf -out ca.crt
  chmod 644 ca.crt
  echo "CA: $PWD/ca.crt"
  openssl x509 -in ca.crt -noout -fingerprint -sha256 -enddate
}

make_server() {
  local ip=${1:-10.129.41.255}
  [[ $ip =~ ^10\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "IP must be in 10.0.0.0/8, the CA's range: $ip"
  [[ -e ca.key ]] || die "no ca.key in $PWD; run 'make-certs.sh ca $PWD' first"
  cat > server.ext <<EOF
[v3_server]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
subjectAltName = IP:${ip}, DNS:ip-${ip//./-}.ec2.internal, DNS:zaphira-fineract, DNS:fineract-server, DNS:localhost, IP:127.0.0.1
EOF
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out server.key
  openssl req -new -key server.key -subj "/CN=zaphira-fineract" -out server.csr
  openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key \
    -set_serial "0x$(openssl rand -hex 16)" -sha256 -days "$SERVER_DAYS" \
    -extfile server.ext -extensions v3_server -out server.crt
  chmod 644 server.crt
  openssl verify -x509_strict -CAfile ca.crt server.crt

  P12PASS=$(openssl rand -hex 24)
  export P12PASS
  rm -f fineract.p12
  openssl pkcs12 -export -name fineract -inkey server.key -in server.crt \
    -certfile ca.crt -passout env:P12PASS -out fineract.p12
  cat > fineract-tls.env <<EOF
# Read by docker-compose.override.yml (optional env_file). Not in git.
FINERACT_SERVER_SSL_KEY_STORE=file:/etc/fineract/tls/fineract.p12
FINERACT_SERVER_SSL_KEY_STORE_PASSWORD=${P12PASS}
SERVER_SSL_KEYSTORETYPE=PKCS12
EOF
  echo "Keystore: $PWD/fineract.p12 and $PWD/fineract-tls.env"
  openssl x509 -in server.crt -noout -enddate -ext subjectAltName
}

case "${1:-}" in
  ca) use_dir "${2:-}"; make_ca ;;
  server) use_dir "${2:-}"; make_server "${3:-}" ;;
  *) echo "usage: make-certs.sh ca DIR | make-certs.sh server DIR [IP]" >&2; exit 2 ;;
esac
