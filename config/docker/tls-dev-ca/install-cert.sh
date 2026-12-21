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
# Installs a keystore made by make-certs.sh and restarts Fineract with it.
# Runs on the Fineract host, as the user that runs Docker Compose.
#
#   install-cert.sh check   STAGE   checks the keystore; changes nothing
#   install-cert.sh install STAGE   copies it into config/docker/tls/, recreates
#                                   the fineract container (~100 s without the
#                                   API), then runs verify
#   install-cert.sh verify  [CA]    checks the running API with verification on
#
# STAGE is a directory holding fineract.p12 and fineract-tls.env, and ca.crt
# when the CA itself is new. CA defaults to STAGE/ca.crt during install,
# otherwise to fineract-dev-ca.crt next to this script.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
cd "$HERE/../../.."
DEST=config/docker/tls
IMAGE=fineract:latest

die() { echo "install-cert.sh: $*" >&2; exit 1; }

p12_password() {
  sed -n 's/^FINERACT_SERVER_SSL_KEY_STORE_PASSWORD=//p' "$1/fineract-tls.env"
}

check() {
  local stage=$1 ca
  [[ -f $stage/fineract.p12 && -f $stage/fineract-tls.env ]] \
    || die "$stage must hold fineract.p12 and fineract-tls.env"
  ca=$stage/ca.crt; [[ -f $ca ]] || ca=$HERE/fineract-dev-ca.crt
  P12PASS=$(p12_password "$stage")
  export P12PASS
  [[ -n $P12PASS ]] || die "no keystore password in $stage/fineract-tls.env"

  echo "--- certificate in the keystore, checked against $ca"
  LEAF=$(mktemp)
  trap 'rm -f "$LEAF"' EXIT
  openssl pkcs12 -in "$stage/fineract.p12" -clcerts -nokeys -passin env:P12PASS \
    | openssl x509 -out "$LEAF"
  openssl x509 -in "$LEAF" -noout -subject -enddate -ext subjectAltName
  openssl verify -CAfile "$ca" "$LEAF" >/dev/null \
    || die "the certificate in $stage/fineract.p12 was not issued by $ca"
  echo "issued by $ca: OK"

  echo "--- keystore opened by the image's Java"
  docker run --rm --user "$(id -u):$(id -g)" --entrypoint keytool \
    -v "$(cd "$stage" && pwd)/fineract.p12:/tmp/fineract.p12:ro" "$IMAGE" \
    -list -storetype PKCS12 -keystore /tmp/fineract.p12 -storepass "$P12PASS" \
    2>&1 | grep 'PrivateKeyEntry' || die "the image's keytool cannot open the keystore"
}

install_cert() {
  local stage=$1 user ca
  check "$stage"
  # The container runs as the uid:gid in the compose file (FINERACT_USER and
  # FINERACT_GROUP, 1000:1000 by default), which need not be the host user.
  user=$(docker compose config --format json \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["services"]["fineract"]["user"])')
  mkdir -p "$DEST"
  chmod 755 "$DEST"
  sudo install -o "${user%%:*}" -g "${user##*:}" -m 0400 "$stage/fineract.p12" "$DEST/fineract.p12"
  install -m 0600 "$stage/fineract-tls.env" "$DEST/fineract-tls.env"

  echo "--- recreating fineract: $(date -u)"
  # Tomcat reads the keystore only at startup, so recreate even if the
  # compose configuration looks unchanged.
  docker compose up -d --no-deps --force-recreate fineract
  local status
  for _ in $(seq 1 60); do
    status=$(docker inspect -f '{{.State.Health.Status}}' fineract-fineract-1)
    [[ $status == healthy ]] && break
    sleep 5
  done
  [[ $status == healthy ]] || die "fineract not healthy after 300 s; see docker compose logs fineract"
  echo "healthy: $(date -u)"
  ca=$stage/ca.crt; [[ -f $ca ]] || ca=$HERE/fineract-dev-ca.crt
  verify "$ca"
}

verify() {
  local ca=${1:-$HERE/fineract-dev-ca.crt} ip host failed=0
  [[ -f $ca ]] || die "no CA certificate at $ca"
  ip=$(hostname -I | awk '{print $1}')
  echo "--- API over TLS with verification on, trusting $ca"
  for host in "$ip" localhost; do
    curl -sS --cacert "$ca" -o /dev/null -m 15 \
      -w "https://$host:8443 -> HTTP %{http_code}\n" \
      "https://$host:8443/fineract-provider/actuator/health" || failed=1
  done
  openssl s_client -connect "$ip:8443" -CAfile "$ca" -verify_ip "$ip" \
    -verify_return_error </dev/null 2>/dev/null \
    | openssl x509 -noout -subject -enddate || failed=1
  [[ $failed == 0 ]] || die "verification failed"
}

case "${1:-}" in
  check) [[ -n ${2:-} ]] || die "usage: install-cert.sh check STAGE"; check "$2" ;;
  install) [[ -n ${2:-} ]] || die "usage: install-cert.sh install STAGE"; install_cert "$2" ;;
  verify) verify "${2:-}" ;;
  *) echo "usage: install-cert.sh check STAGE | install STAGE | verify [CA]" >&2; exit 2 ;;
esac
