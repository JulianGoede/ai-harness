#!/bin/sh

set -eu

if [ -z "${OWUI_URL:-}" ] || [ -z "${OWUI_TOKEN:-}" ]; then
  echo "Error: OWUI_URL and OWUI_TOKEN must be set." >&2
  echo "       Start the gateway with run_gateway, or export both variables" >&2
  echo "       before running docker compose up." >&2
  exit 1
fi

# Preserve the upstream image's entrypoint/CMD contract.
exec /app/docker/prod_entrypoint.sh "$@"
