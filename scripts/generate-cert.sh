#!/usr/bin/env bash
set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
domains_file="$repository_root/certs/domains.txt"
certificate_file="$repository_root/certs/local.pem"
certificate_key_file="$repository_root/certs/local-key.pem"
certificate_names=()

if [[ ! -f "$domains_file" ]]; then
  printf 'Missing %s. Copy examples/domains.txt there and replace the example names.\n' "$domains_file" >&2
  exit 1
fi

while IFS= read -r certificate_name || [[ -n "$certificate_name" ]]; do
  certificate_name="${certificate_name%$'\r'}"
  certificate_name="${certificate_name#"${certificate_name%%[![:space:]]*}"}"
  certificate_name="${certificate_name%"${certificate_name##*[![:space:]]}"}"
  [[ -z "$certificate_name" || "$certificate_name" == \#* ]] && continue
  if [[ "$certificate_name" == -* ]]; then
    printf 'Invalid certificate name in %s: %s\n' "$domains_file" "$certificate_name" >&2
    exit 1
  fi
  certificate_names+=("$certificate_name")
done <"$domains_file"

if (( ${#certificate_names[@]} == 0 )); then
  printf '%s contains no certificate names.\n' "$domains_file" >&2
  exit 1
fi

if ! command -v mkcert >/dev/null 2>&1; then
  echo 'mkcert is unavailable. Run mise install or install mkcert separately.' >&2
  exit 1
fi

mkcert -install

temp_certificate_file="$(mktemp "$repository_root/certs/.local.pem.XXXXXX")"
temp_certificate_key_file="$(mktemp "$repository_root/certs/.local-key.pem.XXXXXX")"

cleanup() {
  rm -f -- "$temp_certificate_file" "$temp_certificate_key_file"
}
trap cleanup EXIT

mkcert \
  -cert-file "$temp_certificate_file" \
  -key-file "$temp_certificate_key_file" \
  "${certificate_names[@]}"

chmod 644 "$temp_certificate_file"
chmod 600 "$temp_certificate_key_file"
mv -f "$temp_certificate_key_file" "$certificate_key_file"
mv -f "$temp_certificate_file" "$certificate_file"

reloaded=0
shopt -s nullglob
for config_file in "$repository_root"/config/*.yaml "$repository_root"/config/*.yml "$repository_root"/config/*.json "$repository_root"/config/*.toml; do
  if grep -q '/certs/local\.pem' "$config_file" 2>/dev/null; then
    touch "$config_file"
    reloaded=1
  fi
done
shopt -u nullglob

printf 'Generated %s and %s for %d names.\n' \
  "$certificate_file" "$certificate_key_file" "${#certificate_names[@]}"
if (( reloaded == 1 )); then
  printf 'Touched Traefik TLS configuration to trigger a live certificate reload.\n'
else
  printf 'Note: add a tls.certificates entry in config/ (see examples/routes.yaml) so Traefik loads /certs/local.pem.\n'
fi
