#!/bin/sh
# Runs the tests against a Postgres of its own in Docker, which is gone afterwards.
#
#   ./test.sh                 the usual version
#   ./test.sh postgres:18     another one
#
# SWARM is the swarm to use, and CPUS the cores that all of it may take, like `11` or `0-3`.
set -e
cd "$(dirname "$0")"
image=${1:-postgres:17-alpine}
work=$(mktemp -d)
name=swarm-pg-$$
trap 'docker rm -f -v "$name" >/dev/null 2>&1; rm -rf "$work"' EXIT
trap 'exit 1' INT TERM

# An authority, and a server at `localhost` that it signed.
key="-newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes"
openssl req -x509 $key -days 2 -subj "/CN=swarm-pg" -addext basicConstraints=critical,CA:TRUE -keyout "$work/ca.key" -out "$work/ca.pem" 2>/dev/null
openssl req $key -subj "/CN=localhost" -keyout "$work/server.key" -out "$work/server.csr" 2>/dev/null
printf 'subjectAltName=DNS:localhost\nbasicConstraints=CA:FALSE\n' > "$work/server.ext"
openssl x509 -req -in "$work/server.csr" -CA "$work/ca.pem" -CAkey "$work/ca.key" -days 2 -extfile "$work/server.ext" -out "$work/server.pem" 2>/dev/null

# Two users whose logins are not safe, to see that they are refused.
cat > "$work/users.sh" <<'END'
psql -U postgres -c "create user clear password 'open'" -c "set password_encryption = md5; create user old password 'old'"
{ echo "host all clear all password"; echo "host all old all md5"; cat "$PGDATA/pg_hba.conf"; } > /tmp/hba && cat /tmp/hba > "$PGDATA/pg_hba.conf"
END
chmod 755 "$work"; chmod 644 "$work"/*

docker run -d --name "$name" ${CPUS:+--cpuset-cpus "$CPUS"} --memory 512m -p 127.0.0.1::5432 -e POSTGRES_PASSWORD='p@ss/word' \
  -v "$work:/given:ro,z" --entrypoint sh "$image" -c '
  cp /given/users.sh /docker-entrypoint-initdb.d/
  cp /given/server.key /given/server.pem /tmp && chown postgres /tmp/server.* && chmod 600 /tmp/server.key
  exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/tmp/server.pem -c ssl_key_file=/tmp/server.key -c fsync=off -c shared_buffers=32MB' >/dev/null
port=$(docker port "$name" 5432 | head -1 | sed 's/.*://')
# While it sets itself up, it only listens inside.
tries=0
until docker exec "$name" pg_isready -q -h 127.0.0.1 -U postgres; do
  tries=$((tries + 1))
  if [ $tries -gt 200 ]; then docker logs "$name"; exit 1; fi
  sleep 0.3
done

export PG_PLACE="localhost:$port/postgres" PG_CA="$work/ca.pem"
${CPUS:+nice -n 19 taskset -c "$CPUS"} ${SWARM:-swarm} test
