#!/usr/bin/env bash
set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
broker_test_suffix="$$-$RANDOM"
broker_test_project="local-broker-test-$broker_test_suffix"
broker_test_network="local-broker-test-$broker_test_suffix"
broker_test_label="local.broker.test.$broker_test_suffix"
fixture_test_project="local-broker-fixture-$broker_test_suffix"
fixture_compose_file="$repository_root/tests/fixtures/compose.yaml"
runtime_root="$repository_root/.test-runtime"
test_runtime_dir=""
cleaned_up=0

teardown() {
  local strict="${1:-0}"
  local status=0

  if (( cleaned_up == 0 )); then
    cleaned_up=1
    if (( strict == 1 )); then
      docker compose --project-name "$fixture_test_project" --file "$fixture_compose_file" down >/dev/null || status=1
      docker compose --project-name "$broker_test_project" --file "$repository_root/compose.yaml" down >/dev/null || status=1
      if docker network inspect "$broker_test_network" >/dev/null 2>&1; then
        printf 'Cleanup failed: network %s still exists.\n' "$broker_test_network" >&2
        status=1
      fi
    else
      docker compose --project-name "$fixture_test_project" --file "$fixture_compose_file" down >/dev/null 2>&1 || true
      docker compose --project-name "$broker_test_project" --file "$repository_root/compose.yaml" down >/dev/null 2>&1 || true
    fi
  fi

  if [[ -n "$test_runtime_dir" && -d "$test_runtime_dir" ]]; then
    rm -rf -- "$test_runtime_dir"
    rmdir "$runtime_root" 2>/dev/null || true
  fi

  return "$status"
}

cleanup() {
  teardown 0
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

dump_broker_logs() {
  docker compose \
    --project-name "$broker_test_project" \
    --file "$repository_root/compose.yaml" \
    logs --tail 50 --no-color >&2 || true
}

probe_https() {
  local probe_host="$1"
  local probe_port="$2"
  local tls_flag="$3"
  local tls_arg="${4:-}"
  local probe_output=""
  local last_error=""
  local err_file="$test_runtime_dir/curl.err"
  local curl_args=(
    --fail
    --silent
    --show-error
    --connect-timeout 2
    --max-time 5
    --noproxy '*'
    --resolve "$probe_host:$probe_port:127.0.0.1"
  )

  if [[ -n "$tls_arg" ]]; then
    curl_args+=("$tls_flag" "$tls_arg")
  else
    curl_args+=("$tls_flag")
  fi

  for _ in {1..30}; do
    if probe_output="$(
      curl "${curl_args[@]}" "https://$probe_host:$probe_port/" 2>"$err_file"
    )" && grep -q '^Hostname:' <<<"$probe_output"; then
      return 0
    fi
    last_error="$(cat "$err_file" 2>/dev/null || true)"
    sleep 1
  done

  printf 'Timed out waiting for https://%s:%s/. Last error: %s\n' \
    "$probe_host" "$probe_port" "${last_error:-unexpected response}" >&2
  dump_broker_logs
  return 1
}

command -v docker >/dev/null 2>&1 || {
  echo 'docker is unavailable. Run mise install and start Docker.' >&2
  exit 1
}
command -v curl >/dev/null 2>&1 || {
  echo 'curl is required for the smoke test.' >&2
  exit 1
}
command -v openssl >/dev/null 2>&1 || {
  echo 'openssl is required for the smoke test.' >&2
  exit 1
}
docker info >/dev/null 2>&1 || {
  echo 'The Docker daemon is unavailable. Start Docker or run task docker:start.' >&2
  exit 1
}

mkdir -p "$runtime_root"
test_runtime_dir="$(mktemp -d "$runtime_root/smoke.XXXXXX")"
mkdir -p "$test_runtime_dir/config" "$test_runtime_dir/certs"

openssl req \
  -x509 \
  -newkey rsa:2048 \
  -nodes \
  -keyout "$test_runtime_dir/certs/local-key.pem" \
  -out "$test_runtime_dir/certs/local.pem" \
  -days 1 \
  -subj '/CN=direct-smoke.localhost' \
  -addext 'subjectAltName=DNS:direct-smoke.localhost' >/dev/null 2>&1
chmod 644 "$test_runtime_dir/certs/local.pem"
chmod 600 "$test_runtime_dir/certs/local-key.pem"

cat >"$test_runtime_dir/config/tls.yaml" <<'EOF'
tls:
  certificates:
    - certFile: /certs/local.pem
      keyFile: /certs/local-key.pem
EOF

export LOCAL_BROKER_BIND_IP=127.0.0.1
export LOCAL_BROKER_HTTP_PORT=0
export LOCAL_BROKER_HTTPS_PORT=0
export LOCAL_BROKER_HTTPS_REDIRECT_TO=websecure
export LOCAL_BROKER_NETWORK="$broker_test_network"
export LOCAL_BROKER_ENABLE_LABEL="$broker_test_label"
export LOCAL_BROKER_CONFIG_DIR="$test_runtime_dir/config"
export LOCAL_BROKER_CERTS_DIR="$test_runtime_dir/certs"
export LOCAL_BROKER_TEST_NETWORK="$broker_test_network"
export LOCAL_BROKER_TEST_ID="broker-test-$broker_test_suffix"
export LOCAL_BROKER_TEST_LABEL="$broker_test_label"

docker compose \
  --project-name "$broker_test_project" \
  --file "$repository_root/compose.yaml" \
  up --detach --wait

docker compose \
  --project-name "$fixture_test_project" \
  --file "$fixture_compose_file" \
  up --detach

broker_http_port="$(
  docker compose \
    --project-name "$broker_test_project" \
    --file "$repository_root/compose.yaml" \
    port traefik 80 | head -n 1 | awk -F: '{print $NF}'
)"
broker_https_port="$(
  docker compose \
    --project-name "$broker_test_project" \
    --file "$repository_root/compose.yaml" \
    port traefik 443 | head -n 1 | awk -F: '{print $NF}'
)"

probe_https direct-smoke.localhost "$broker_https_port" --cacert "$test_runtime_dir/certs/local.pem"
probe_https edge-smoke.localhost "$broker_https_port" --insecure

unlisted_status="$(
  curl \
    --silent \
    --insecure \
    --connect-timeout 2 \
    --max-time 5 \
    --output /dev/null \
    --write-out '%{http_code}' \
    --noproxy '*' \
    --resolve "unlisted-smoke.localhost:$broker_https_port:127.0.0.1" \
    "https://unlisted-smoke.localhost:$broker_https_port/"
)"
if [[ "$unlisted_status" != "404" ]]; then
  printf 'Unlisted container returned %s, want 404 (opt-in constraint failed).\n' "$unlisted_status" >&2
  dump_broker_logs
  exit 1
fi

redirect_info="$(
  curl \
    --silent \
    --connect-timeout 2 \
    --max-time 5 \
    --output /dev/null \
    --write-out '%{http_code} %{redirect_url}' \
    --noproxy '*' \
    --resolve "direct-smoke.localhost:$broker_http_port:127.0.0.1" \
    "http://direct-smoke.localhost:$broker_http_port/"
)"
redirect_status="${redirect_info%% *}"
redirect_location="${redirect_info#* }"
if [[ "$redirect_status" != "301" && "$redirect_status" != "308" ]]; then
  printf 'HTTP redirect returned %s, want a permanent redirect.\n' "$redirect_status" >&2
  exit 1
fi
if [[ "$redirect_location" != "https://direct-smoke.localhost/" ]]; then
  printf 'HTTP redirect Location was %s, want https://direct-smoke.localhost/.\n' "$redirect_location" >&2
  exit 1
fi

teardown 1

printf 'PASS: direct HTTPS discovery, TLS cert loading, opt-in isolation, TLS passthrough, HTTP redirect, and cleanup\n'
