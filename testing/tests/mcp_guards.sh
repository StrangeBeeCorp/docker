#!/usr/bin/env bash

set -uo pipefail

# shellcheck source=testing/tests/mcp_lib.sh
source "$(dirname "$0")/mcp_lib.sh"

check_config_read_only() {
  local read_only
  read_only=$(docker compose config --format json 2>/dev/null \
    | jq -r '[.services["thehive-mcp"].volumes[]? | select(.target == "/app/config") | .read_only // false]
      | if length == 0 then "no mount" else first end')
  [[ "${read_only}" == "true" ]] || {
    error "the volume of thehive-mcp at /app/config has read_only '${read_only}' (expected 'true')"; return 1
  }
  success "the volume of thehive-mcp at /app/config is read-only"
}

check_limit_on_mcp_only() {
  local key code
  key=$(key_file "${ADMIN_USER}") || return 1
  hold_streams 20 "${key}" || {
    release_streams; return 1
  }
  code=$(curl_api -o /dev/null -w '%{http_code}' "${THEHIVE_URL}/api/status" 2>/dev/null) || true
  release_streams
  if [[ "${code}" == "503" ]]; then
    error "with 20 connections held on /mcp, GET /thehive/api/status -> HTTP 503 (expected not 503)"
    return 1
  fi
  success "with 20 connections held on /mcp, GET /thehive/api/status -> HTTP ${code}"
}

main() {
  info "=== TheHive MCP server guards test ==="
  check_prerequisites
  local failed=0
  check_config_read_only || failed=1
  check_limit_on_mcp_only || failed=1
  if [[ "${failed}" == 0 ]]; then
    success "=== TheHive MCP server guards test PASSED ==="
  else
    error "=== TheHive MCP server guards test FAILED ==="
  fi
  exit "${failed}"
}

main
