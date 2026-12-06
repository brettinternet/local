#!/usr/bin/env bash

set -euo pipefail

share_host="${LOCAL_BROKER_SHARE_HOST:-}"

if [[ -z "$share_host" ]]; then
  printf '%s\n' 'Set HOST to the route hostname, for example: task share HOST=app.local.example.test' >&2
  exit 2
fi

hostname_regex='^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$'

if (( ${#share_host} > 253 )) || [[ ! "$share_host" =~ $hostname_regex ]]; then
  printf 'HOST must be one hostname without a scheme, port, or path: %s\n' "$share_host" >&2
  exit 2
fi

if ! command -v cloudflared >/dev/null 2>&1; then
  echo 'cloudflared is unavailable. Run mise install or install cloudflared separately.' >&2
  exit 1
fi

bind_ip="${LOCAL_BROKER_BIND_IP:-127.0.0.1}"
https_port="${LOCAL_BROKER_HTTPS_PORT:-443}"

case "$bind_ip" in
  0.0.0.0 | :: | '[::]') origin_host=127.0.0.1 ;;
  *) origin_host="$bind_ip" ;;
esac

if [[ "$origin_host" == *:* && "$origin_host" != \[*\] ]]; then
  origin_host="[${origin_host}]"
fi

origin_url="https://${origin_host}:${https_port}"

if command -v curl >/dev/null 2>&1; then
  if ! preflight_err="$(
    curl \
      --silent \
      --show-error \
      --output /dev/null \
      --connect-timeout 3 \
      --max-time 5 \
      --noproxy '*' \
      --resolve "${share_host}:${https_port}:${origin_host}" \
      "https://${share_host}:${https_port}/" 2>&1
  )"; then
    printf 'Broker preflight failed for https://%s via %s: %s\n' "$share_host" "$origin_url" "$preflight_err" >&2
    printf '%s\n' 'Ensure the broker is running and serves a locally trusted certificate for this hostname.' >&2
    exit 1
  fi
fi

printf 'Temporarily sharing https://%s through Cloudflare.\n' "$share_host"
printf '%s\n' 'Anyone with the generated URL can reach this route. Press Ctrl-C to stop sharing.'
printf '%s\n\n' 'The public trycloudflare.com URL will appear below.'

exec cloudflared tunnel \
  --no-autoupdate \
  --config <(printf '{}\n') \
  --url "$origin_url" \
  --http-host-header "$share_host" \
  --origin-server-name "$share_host"
