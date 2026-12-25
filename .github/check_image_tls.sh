#!/usr/bin/env bash
# check_image_tls.sh start            starts a PostgreSQL, a Valkey and a ClickHouse, each with a certificate its owner made:
#                                     X.509 version 1, its name in the CN alone, signed by itself
# check_image_tls.sh server IMAGE     `oneuptime migrate --check-connection` of IMAGE uses all three over TLS with that certificate
#                                     as the CA, and says why it refuses each with another CA
# check_image_tls.sh runner IMAGE     what the runner of IMAGE logs of an https:// server with such a certificate, without and with its CA
set -euo pipefail
D=/tmp/image-tls
certificate() { # NAME
  mkdir -p "$D/$1"
  openssl req -new -newkey rsa:2048 -nodes -subj "/CN=localhost" -keyout "$D/$1/key.pem" -out "$D/$1/request.pem" 2> /dev/null
  openssl x509 -req -in "$D/$1/request.pem" -signkey "$D/$1/key.pem" -days 30 -out "$D/$1/cert.pem" 2> /dev/null
  chmod 755 "$D/$1"; chmod 644 "$D/$1"/*.pem
}
start() {
  for name in postgres valkey clickhouse other; do certificate "$name"; done
  openssl x509 -in "$D/postgres/cert.pem" -noout -text | grep -E "Version:|Issuer:|Subject:"
  sudo chown 999:999 "$D/postgres/key.pem"; sudo chmod 600 "$D/postgres/key.pem"
  docker run -d --name tls-postgres -p 127.0.0.1:55432:5432 -e POSTGRES_PASSWORD=postgres -v "$D/postgres:/certs:ro" \
    mirror.gcr.io/library/postgres:15 -c ssl=on -c ssl_cert_file=/certs/cert.pem -c ssl_key_file=/certs/key.pem
  docker run -d --name tls-valkey -p 127.0.0.1:56379:6379 -v "$D/valkey:/certs:ro" mirror.gcr.io/valkey/valkey:9.1-alpine \
    valkey-server --port 0 --tls-port 6379 --tls-cert-file /certs/cert.pem --tls-key-file /certs/key.pem \
    --tls-ca-cert-file /certs/cert.pem --tls-auth-clients no --requirepass secret
  cat > "$D/clickhouse.xml" <<'XML'
<clickhouse>
  <https_port>8443</https_port>
  <openSSL><server>
    <certificateFile>/certs/cert.pem</certificateFile>
    <privateKeyFile>/certs/key.pem</privateKeyFile>
    <verificationMode>none</verificationMode>
  </server></openSSL>
</clickhouse>
XML
  docker run -d --name tls-clickhouse -p 127.0.0.1:58443:8443 -e CLICKHOUSE_PASSWORD=password -v "$D/clickhouse:/certs:ro" \
    -v "$D/clickhouse.xml:/etc/clickhouse-server/config.d/tls.xml:ro" mirror.gcr.io/clickhouse/clickhouse-server:26.7.38.18
  for _ in $(seq 1 60); do
    if docker exec tls-postgres pg_isready -h 127.0.0.1 -U postgres > /dev/null \
      && docker exec tls-valkey valkey-cli --tls --insecure -a secret ping 2> /dev/null | grep -q PONG \
      && curl -fsk https://127.0.0.1:58443/ping > /dev/null; then echo "all three answer over TLS"; return; fi
    sleep 2
  done
  docker logs --tail 30 tls-postgres; docker logs --tail 30 tls-valkey; docker logs --tail 30 tls-clickhouse
  echo "the servers did not start"; return 1
}
asks() { # IMAGE CA-OF-POSTGRES CA-OF-VALKEY CA-OF-CLICKHOUSE
  docker run --rm --network host --entrypoint /usr/local/bin/oneuptime \
    -e DATABASE_HOST=localhost -e DATABASE_PORT=55432 -e DATABASE_USERNAME=postgres -e DATABASE_PASSWORD=postgres \
    -e DATABASE_NAME=postgres -e DATABASE_SSL_REJECT_UNAUTHORIZED=true -e DATABASE_SSL_CA="$(cat "$D/$2/cert.pem")" \
    -e VALKEY_HOST=localhost -e VALKEY_PORT=56379 -e VALKEY_PASSWORD=secret -e VALKEY_TLS_CA="$(cat "$D/$3/cert.pem")" \
    -e CLICKHOUSE_HOST=localhost -e CLICKHOUSE_PORT=58443 -e CLICKHOUSE_USER=default -e CLICKHOUSE_PASSWORD=password \
    -e CLICKHOUSE_DATABASE=default -e CLICKHOUSE_TLS_CA="$(cat "$D/$4/cert.pem")" "$1" migrate --check-connection
}
server() { # IMAGE
  local said
  docker run --rm --entrypoint /usr/local/bin/oneuptime "$1" --version || true   # it ends with status 1, on main too
  said=$(asks "$1" postgres valkey clickhouse 2>&1) || { echo "$said"; echo "FAILED: refused with their own certificates as the CA"; return 1; }
  echo "$said"
  [ "$(grep -o '":"ok"' <<< "$said" | wc -l)" = 3 ] || { echo "FAILED: not all three answered"; return 1; }
  if said=$(asks "$1" other other other 2>&1); then echo "$said"; echo "FAILED: taken with another CA"; return 1; fi
  echo "$said"
  [ "$(grep -c 'TLS failed' <<< "$said")" = 3 ] || { echo "FAILED: not each of the three refusals is named"; return 1; }
  echo "PASSED: $1 uses all three over TLS, and refuses them with another CA"
}
runner() { # IMAGE
  local ca
  for ca in "" /certs/cert.pem; do
    echo "--- NODE_EXTRA_CA_CERTS=$ca"
    timeout 25 docker run --rm --network host -v "$D/clickhouse:/certs:ro" -e NODE_EXTRA_CA_CERTS="$ca" -e ONEUPTIME_URL=https://localhost:58443 \
      -e ONEUPTIME_RUNNER_ID=11111111-1111-4111-8111-111111111111 -e ONEUPTIME_RUNNER_KEY=the-runner-key -e PORT=39875 "$1" 2>&1 | cut -c1-400 | head -12 || true
  done
}
"$@"
