#!/usr/bin/env bash
# Runs the built API and frontend images together against real Postgres, Redis
# and RabbitMQ: migrates, creates a user, logs in the way the browser does
# (cross-origin cookie and CSRF token), then checks every container shuts down
# cleanly.
#
# usage: smoke-test.sh <api-image> <frontend-image>
#
# Run from the repository root. Needs only Docker, with ports 3000 and 8080
# free. The containers are removed on exit, after their logs are printed.
set -euo pipefail

api="${1:?api image}"
frontend="${2:?frontend image}"
network=starter-app-smoke
api_url=http://localhost:8080
origin=http://localhost:3000
export SMOKE_EMAIL=smoke@example.com
export SMOKE_PASSWORD=smoke-test-password-not-for-production
jar="$(mktemp)"

# Database and broker passwords are local-only values, as in docker-compose.yml.
api_env=(
  -e APP_NAME=starter_app -e "APP_URL=$api_url"
  -e "APP_KEY=base64:$(head -c 32 /dev/urandom | base64)" # throwaway, new on every run
  -e "FRONTEND_URLS=$origin" -e SANCTUM_STATEFUL_DOMAINS=localhost:3000
  -e DB_CONNECTION=pgsql -e DB_HOST=postgres -e DB_DATABASE=starter_app
  -e DB_USERNAME=starter_app_app -e DB_PASSWORD=starter_app_app_local_only
  -e REDIS_HOST=redis -e SESSION_DRIVER=redis -e CACHE_STORE=redis
  -e QUEUE_CONNECTION=rabbitmq -e RABBITMQ_HOST=rabbitmq
  -e RABBITMQ_USER=starter_app -e RABBITMQ_PASSWORD=starter_app_rabbitmq_local_only
)

containers=(starter-app-smoke-api starter-app-smoke-worker starter-app-smoke-frontend)

cleanup() {
  for c in starter-app-smoke-db starter-app-smoke-redis starter-app-smoke-rabbitmq "${containers[@]}"; do
    echo "--- $c logs"
    docker logs "$c" 2>&1 || true
  done
  docker rm -fv "${containers[@]}" starter-app-smoke-db starter-app-smoke-redis \
    starter-app-smoke-rabbitmq >/dev/null 2>&1 || true
  docker network rm "$network" >/dev/null 2>&1 || true
  rm -f "$jar"
}
trap cleanup EXIT

fail() {
  echo "::error::$1"
  exit 1
}

# wait_for <command...>: retries for up to two minutes.
wait_for() {
  for _ in $(seq 1 60); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  return 1
}

docker network create "$network" >/dev/null
docker run -d --name starter-app-smoke-db --network "$network" --network-alias postgres \
  -e POSTGRES_PASSWORD=postgres_superuser_local_only \
  -v "$PWD/docker/postgres/init:/docker-entrypoint-initdb.d:ro" \
  mirror.gcr.io/library/postgres:17 >/dev/null
docker run -d --name starter-app-smoke-redis --network "$network" --network-alias redis \
  mirror.gcr.io/library/redis:7-alpine >/dev/null
docker run -d --name starter-app-smoke-rabbitmq --network "$network" --network-alias rabbitmq \
  -e RABBITMQ_DEFAULT_USER=starter_app -e RABBITMQ_DEFAULT_PASS=starter_app_rabbitmq_local_only \
  mirror.gcr.io/library/rabbitmq:4-management-alpine >/dev/null
# -h forces TCP, which opens only after the init scripts have run.
wait_for docker exec starter-app-smoke-db pg_isready -q -h 127.0.0.1 -U postgres ||
  fail "PostgreSQL never became ready"
# As the broker's own user: run as root while it is still starting, the check
# creates an Erlang cookie the broker cannot read, and the broker exits.
wait_for docker exec --user rabbitmq starter-app-smoke-rabbitmq rabbitmq-diagnostics -q check_port_connectivity ||
  fail "RabbitMQ never became ready"

docker run --rm --network "$network" "${api_env[@]}" \
  -e DB_MIGRATOR_HOST=postgres -e DB_MIGRATOR_DATABASE=starter_app \
  -e DB_MIGRATOR_USERNAME=starter_app_migrator \
  -e DB_MIGRATOR_PASSWORD=starter_app_migrator_local_only \
  "$api" php artisan migrate --database=pgsql_migrator --force

docker run -d --name starter-app-smoke-api --network "$network" -p 8080:8080 \
  "${api_env[@]}" "$api" >/dev/null
# The image stops Apache with SIGWINCH; the worker exits on SIGTERM.
docker run -d --name starter-app-smoke-worker --network "$network" --stop-signal SIGTERM \
  "${api_env[@]}" "$api" php artisan queue:work --tries=3 >/dev/null
# The API address is set at run time, as a deployment would.
docker run -d --name starter-app-smoke-frontend --network "$network" -p 3000:3000 \
  -e "NUXT_PUBLIC_API_ORIGIN=$api_url" -e "NUXT_PUBLIC_API_BASE=$api_url/api" \
  "$frontend" >/dev/null
wait_for curl -fsS "$api_url/api/ready" || fail "the API never became ready"
wait_for curl -fsS "$origin/login" || fail "the frontend never became ready"

# There is no registration endpoint, so create the user as an operator would.
# shellcheck disable=SC2016 # PHP code, not shell variables
docker exec -e HOME=/tmp -e SMOKE_EMAIL -e SMOKE_PASSWORD starter-app-smoke-api \
  php artisan tinker --execute='App\Models\User::query()->create(["name" => "Smoke Test",
    "email" => getenv("SMOKE_EMAIL"), "password" => getenv("SMOKE_PASSWORD")]);'

page="$(curl -fsS "$origin/login")"
grep -qF "$api_url/api" <<<"$page" || fail "the frontend did not pick up the API address"

# call <curl arguments...>: a request from the frontend's origin, with cookies
# and, once there is one, the CSRF token.
call() {
  local token
  token="$(awk '$6 == "XSRF-TOKEN" { print $7 }' "$jar")"
  curl -sS -b "$jar" -c "$jar" -H "Origin: $origin" -H 'Accept: application/json' \
    -H 'Content-Type: application/json' -H "X-XSRF-TOKEN: ${token//%3D/=}" "$@"
}

# login <password>: prints the status code.
login() {
  call -o /dev/null -w '%{http_code}' "$api_url/api/login" \
    --data "{\"email\":\"$SMOKE_EMAIL\",\"password\":\"$1\"}"
}

headers="$(call -D - -o /dev/null "$api_url/sanctum/csrf-cookie")"
grep -qi "^access-control-allow-origin: $origin" <<<"$headers" ||
  fail "the API did not allow the frontend's origin: $headers"

code="$(curl -sS -o /dev/null -w '%{http_code}' -b "$jar" -H "Origin: $origin" \
  -H 'Accept: application/json' -H 'Content-Type: application/json' "$api_url/api/login" \
  --data "{\"email\":\"$SMOKE_EMAIL\",\"password\":\"$SMOKE_PASSWORD\"}")"
[ "$code" = 419 ] || fail "a login without a CSRF token got $code"
code="$(call -o /dev/null -w '%{http_code}' "$api_url/api/me")"
[ "$code" = 401 ] || fail "/api/me answered $code without a login"
code="$(login wrong-password)"
[ "$code" = 401 ] || fail "a wrong password got $code"
code="$(login "$SMOKE_PASSWORD")"
[ "$code" = 200 ] || fail "login got $code"
me="$(call "$api_url/api/me")"
grep -qF "$SMOKE_EMAIL" <<<"$me" || fail "the session did not identify the user: $me"
echo "logged in from the frontend's origin and read the account"

[ "$(docker inspect -f '{{.State.Running}}' starter-app-smoke-worker)" = true ] ||
  fail "the queue worker stopped"

for c in "${containers[@]}"; do
  docker stop --time 30 "$c" >/dev/null
  exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$c")
  [ "$exit_code" = 0 ] || fail "$c exited with code $exit_code on shutdown"
done
