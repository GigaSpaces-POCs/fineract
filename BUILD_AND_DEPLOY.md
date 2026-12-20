# Build and Deploy Instructions

Builds the `fineract` container image and runs it alongside the local
observability stack (Prometheus, Tempo, Grafana) and a Kafka broker.

## Prerequisites

- **JDK 25.** `build.gradle` pins the Gradle toolchain to Java 25, and Gradle
  itself must *run* on 21+ because two buildscript plugins
  (`cucumber-runner`, `swagger-brake`) require it at configuration time. There
  is no toolchain resolver configured, so Gradle will not download a JDK for
  you - it must already be installed.
- **Docker** with the Compose plugin (`docker compose`, v2+). The image is
  built straight into the Docker daemon, so a daemon is required even for the
  build step.
- Gradle itself is provided by the wrapper in this repository.

Verify the toolchain is visible before building:

```bash
java -version            # expect 25.x
./gradlew javaToolchains # expect an entry for JDK 25
```

If your system default is an older JDK, either point Gradle at 25 for this
user:

```bash
echo 'org.gradle.java.home=/path/to/jdk-25' >> ~/.gradle/gradle.properties
```

or export `JAVA_HOME=/path/to/jdk-25` for the build.

## Step 1: Build the image

From the repository root:

```bash
./gradlew :fineract-provider:jibDockerBuild -x test
```

This uses [jib](https://github.com/GoogleContainerTools/jib) - there is no
Dockerfile in this repository - and produces `fineract:latest` plus a
version-tagged image in the local Docker daemon. Expect roughly 3-5 minutes on
a warm Gradle cache.

Confirm the image exists:

```bash
docker images fineract
```

## Step 2: Prepare the log bind mount

The compose files run the container as `${FINERACT_USER:-1000}` and bind-mount
`build/fineract/logs`. If your host UID is not 1000, that directory is not
writable by the container. This only matters once file logging is switched on
(`config/docker/env/debug.env` sets `-Dlogging.config`), but it costs nothing
to get right up front:

```bash
mkdir -p build/fineract/logs
printf 'FINERACT_USER=%s\nFINERACT_GROUP=%s\n' "$(id -u)" "$(id -g)" > .env
```

Compose reads `.env` from the repository root automatically. Note that
`FINERACT_USER` in `config/docker/env/fineract-common.env` does **not** control
this - that file is an `env_file`, which only injects variables into the
running container and is never consulted for Compose's own `${...}`
substitution.

## Step 3: Start the stack

```bash
docker compose up -d
```

`docker-compose.override.yml` is picked up automatically alongside
`docker-compose.yml` and adds Prometheus, Tempo, Grafana and Kafka.

First start runs the full Liquibase migration; the application needs roughly
two minutes before it answers. Watch progress with:

```bash
docker compose logs -f fineract
```

It is ready when the log reports `Started ServerApplication`.

## Step 4: Verify

```bash
docker compose ps                       # all services up, fineract healthy
curl -sk https://localhost:8443/fineract-provider/actuator/prometheus | head
```

Check that request URIs are normalized rather than reported as `UNKNOWN`:

```bash
curl -sk https://localhost:8443/fineract-provider/actuator/prometheus \
  | grep '^http_server_requests_seconds_count'
```

Expect entries such as `uri="/api/v1/offices/{id}"`, and no `uri="UNKNOWN"`.

Endpoints:

| Service    | Address                                         |
| ---------- | ----------------------------------------------- |
| Fineract   | https://localhost:8443/fineract-provider/api/v1 |
| Grafana    | http://localhost:3000 (admin/admin)             |
| Prometheus | http://localhost:9090                           |
| Tempo      | http://localhost:3200                           |
| PostgreSQL | localhost:5432 (see below)                      |
| Kafka      | kafka:9092, compose network only (see below)    |

API credentials are `mifos` / `password` with the header
`Fineract-Platform-TenantId: default`.

### PostgreSQL

Two databases: `fineract_tenants` (the tenant registry) and
`fineract_default` (the data of tenant `default`). Fineract connects as
`postgres`; the cluster superuser is `root`. Both passwords are in
`config/docker/env/postgresql.env` (`FINERACT_DB_PASS` and
`POSTGRES_PASSWORD`). SSL is off.

```bash
# from the host, with a local psql
set -a; . config/docker/env/postgresql.env; set +a
PGPASSWORD=$FINERACT_DB_PASS psql \
  "host=localhost port=5432 user=postgres dbname=fineract_default sslmode=disable"

# or without one
docker compose exec db psql -U root -d fineract_default
```

### Kafka

Fineract publishes external business events, Avro encoded, to the topic
`external-events` (10 partitions).

Kafka is only usable from containers on the compose network, at
`kafka:9092`. Port 9092 is published on the host, but the broker advertises
itself as `kafka:9092` (`KAFKA_ADVERTISED_LISTENERS` in
`config/docker/env/kafka-server.env`). A client on the host therefore
connects to `localhost:9092`, is told to use `kafka:9092`, and fails with
`UnknownHostException: kafka`. Use the tools inside the broker container:

```bash
docker compose exec kafka /opt/kafka/bin/kafka-topics.sh \
  --bootstrap-server kafka:9092 --list
docker compose exec kafka /opt/kafka/bin/kafka-get-offsets.sh \
  --bootstrap-server kafka:9092 --topic external-events
docker compose exec kafka /opt/kafka/bin/kafka-console-consumer.sh \
  --bootstrap-server kafka:9092 --topic external-events \
  --from-beginning --max-messages 5 --timeout-ms 10000
```

Only event types enabled in `m_external_event_configuration` are produced;
all of them ship disabled (see Troubleshooting).

## TLS certificate clients can verify

The image bundles the stock Mifos keystore: `CN=localhost`, no subject
alternative name, expired 2024-05-06. Clients that keep certificate
verification on cannot connect to it. The dev instance `zaphira-fineract`
(10.129.41.255) therefore serves a certificate issued by a small private CA
instead (since 2026-12-20).

**How it is wired.** `docker-compose.override.yml` loads
`config/docker/tls/fineract-tls.env` if it exists and mounts
`config/docker/tls/` at `/etc/fineract/tls`. The env file points
`FINERACT_SERVER_SSL_KEY_STORE` at `fineract.p12` there and holds the keystore
password. Git ignores the directory. Without the env file, Fineract uses the
bundled keystore as before, so other checkouts are unaffected.

**What is where.**

| Item | Where | Notes |
| --- | --- | --- |
| CA certificate (public) | `config/docker/tls-dev-ca/fineract-dev-ca.crt` | "Zaphira Fineract Dev CA", valid until 2036-12-17, SHA-256 fingerprint `6C:C7:D6:70:05:95:E6:1B:FD:52:A7:D4:9F:AA:A0:C1:F6:E3:3C:2F:BF:59:E6:BB:1C:FA:C8:43:87:82:EE:CC`. Clients trust this file. The Zaphira repository (Yoram Weinreb) has a copy. |
| CA private key `ca.key` | the CA directory on the project owner's Mac (`local-notes/tls/`) | Never on the Fineract host, never in git. Not backed up, by choice: if it is lost, replace the CA (below). |
| Server keystore | `config/docker/tls/` on the Fineract host | Certificate valid until **2028-12-19** for `10.129.41.255`, `ip-10-129-41-255.ec2.internal`, `zaphira-fineract`, `fineract-server`, `localhost`, `127.0.0.1`. |
| Scripts | `config/docker/tls-dev-ca/make-certs.sh` (where the CA is), `install-cert.sh` (on the Fineract host) | Each prints its usage when run without arguments. |

The CA can sign only for `10.0.0.0/8`, `127.0.0.0/8`, `localhost`,
`*.ec2.internal`, `zaphira-fineract` and `fineract-server`. A client that
trusts it is therefore not exposed for any other site, even if `ca.key` leaks.

**Clients.** Trust `fineract-dev-ca.crt` and keep verification on:

```bash
curl --cacert config/docker/tls-dev-ca/fineract-dev-ca.crt \
  -u mifos:password -H 'Fineract-Platform-TenantId: default' \
  https://10.129.41.255:8443/fineract-provider/api/v1/offices
```

In Python use `ssl.create_default_context(cafile=...)` or
`REQUESTS_CA_BUNDLE`; in Node use `NODE_EXTRA_CA_CERTS`. Browsers warn unless
the CA is imported.

### Renew the server certificate, or issue one for a new IP

Do this before 2028-12-19, or when the host's private IP changes (for example,
a restore to a new instance). The CA stays the same, so **clients need
nothing**: the `fineract-dev-ca.crt` they already have keeps working.

```bash
# where the CA is (CA_DIR holds ca.key and ca.crt)
config/docker/tls-dev-ca/make-certs.sh server CA_DIR 10.129.41.255
ssh fineract 'mkdir -p -m 700 ~/tls-stage'
scp CA_DIR/fineract.p12 CA_DIR/fineract-tls.env fineract:tls-stage/

# on the Fineract host, in the checkout
config/docker/tls-dev-ca/install-cert.sh check ~/tls-stage     # changes nothing
config/docker/tls-dev-ca/install-cert.sh install ~/tls-stage   # ~100 s without the API
rm -r ~/tls-stage
```

`install` copies the keystore so the container user (uid 1000 by default; the
host user may differ) can read it, recreates `fineract`, waits until it is
healthy, and checks the API by IP and by `localhost` with verification on.
`install-cert.sh verify` repeats that check at any time.

### Replace the CA (if `ca.key` is lost or exposed)

A new CA has a different key, so certificates it signs do not chain to the old
`fineract-dev-ca.crt`. Every client must swap in the new file.

1. Create the CA and a server certificate in a new directory outside git:
   `make-certs.sh ca NEW_DIR`, then `make-certs.sh server NEW_DIR 10.129.41.255`.
2. Copy `fineract.p12`, `fineract-tls.env` **and `ca.crt`** to `~/tls-stage` on
   the host and run `install-cert.sh install ~/tls-stage`. With `ca.crt` in the
   stage directory, the checks use the new CA.
3. Replace `config/docker/tls-dev-ca/fineract-dev-ca.crt` with the new `ca.crt`
   in a pull request, and update the dates and fingerprint in this section.
4. Send the new `ca.crt` to everyone who trusts the old one (the Zaphira
   repository). Until they swap it in, their verification fails.

### Go back to the bundled certificate

```bash
rm config/docker/tls/fineract-tls.env
docker compose up -d --no-deps --force-recreate fineract
```

## Troubleshooting

**`Dependency requires at least JVM runtime version 21. This build uses a Java 17 JVM.`**
Gradle is running on too old a JDK. See Prerequisites - this is about the JVM
Gradle runs on, not the toolchain it compiles with.

**`No matching toolchain found for JavaLanguageVersion 25`**
JDK 25 is installed but Gradle cannot see it. Check `./gradlew javaToolchains`
and set `org.gradle.java.home` as above.

**Application will not start.** `docker compose logs fineract`. If it exits
during migration, check that `db` is healthy first - `fineract` waits on its
healthcheck.

**Kafka topic stays empty.** External event *types* are all disabled by
default (`m_external_event_configuration`), independently of
`FINERACT_EXTERNAL_EVENTS_KAFKA_ENABLED`. Enable the ones you need:

```bash
curl -sk -X PUT https://localhost:8443/fineract-provider/api/v1/externalevents/configuration \
  -H 'Fineract-Platform-TenantId: default' -H 'Content-Type: application/json' \
  -u mifos:password \
  -d '{"externalEventConfigurations":{"ClientCreateBusinessEvent":true}}'
```

## Changes in this branch

See [CHANGES_LOG.md](CHANGES_LOG.md). In short: HTTP server request URIs are
resolved and normalized in
`FineractServerRequestObservationConvention`, which feeds both metrics and
traces, with `MetricsConfig` applying a cardinality backstop.
