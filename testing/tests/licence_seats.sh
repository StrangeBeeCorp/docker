#!/usr/bin/env bash

set -uo pipefail

THEHIVE_URL="${THEHIVE_URL:-https://127.0.0.1/thehive}"
read -r -a CURL_ARGS <<<"${CURL_OPTS:--sk --connect-timeout 5 --max-time 30}"
ADMIN_USER="${ADMIN_USER:-admin@thehive.local}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-secret}"

info() { echo "[INFO] $1" >&2; }
success() { echo "[SUCCESS] $1" >&2; }
error() { echo "[ERROR] $1" >&2; }

main() {
  info "=== Licence places test ==="
  local status used
  for cmd in curl jq; do
    command -v "${cmd}" >/dev/null 2>&1 || {
      error "${cmd} not found"; exit 1
    }
  done
  status=$(curl "${CURL_ARGS[@]}" -u "${ADMIN_USER}:${ADMIN_PASSWORD}" "${THEHIVE_URL}/api/v1/status" 2>/dev/null) || status=""
  used=$(jq -r '.license.quotas["users.normal"] | "\(.current) of \(.quota)"' <<<"${status}" 2>/dev/null) || used=""
  [[ "${used}" == "1 of 2" ]] || {
    error "GET /api/v1/status on a new stack, before the other checks: quota users.normal -> '${used:-unreadable}' used (expected '1 of 2': the UI account only)"
    error "=== Licence places test FAILED ==="
    exit 1
  }
  success "quota users.normal -> 1 of 2 used: the UI account only"
  success "=== Licence places test PASSED ==="
}

main
