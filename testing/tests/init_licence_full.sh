#!/usr/bin/env bash

set -uo pipefail

# shellcheck source=testing/tests/mcp_lib.sh
source "$(dirname "$0")/mcp_lib.sh"

UI_LOGIN="analyst@thehive.local"
CLIENT_KEY_FILE="./thehive-mcp/secret/analyst-mcp-api-key"
FILLER_PREFIX="licence-filler"
FILLER_MAX=5
FILLERS=()

user_id() {
  thehive_admin 200 GET "/api/v1/user/$1" 2>/dev/null | jq -r '._id // empty' 2>/dev/null
}

delete_user() {
  local id
  id=$(user_id "$1")
  [[ -z "${id}" ]] && return 0
  thehive_admin 204 DELETE "/api/v1/user/${id}/force?organisation=demo" >/dev/null
}

normal_places() {
  thehive_admin 200 GET /api/v1/status 2>/dev/null \
    | jq -r '.license.quotas["users.normal"] | "\(.current) \(.quota)"' 2>/dev/null
}

fill_licence() {
  local current quota i login places
  for ((i = 1; i <= FILLER_MAX; i++)); do
    places=$(normal_places) || places=""
    read -r current quota <<<"${places}"
    [[ -n "${current:-}" && -n "${quota:-}" ]] || {
      error "GET /api/v1/status -> no quota users.normal (expected the places of the trial licence)"; return 1
    }
    [[ "${current}" -ge "${quota}" ]] && return 0
    login="${FILLER_PREFIX}-${i}@thehive.local"
    thehive_admin 201 POST /api/v1/user \
      '{"login":"'"${login}"'","name":"Licence filler","organisation":"demo","profile":"analyst","password":"filler-secret-'"${i}"'"}' \
      >/dev/null || return 1
    FILLERS+=("${login}")
  done
  error "the trial licence still has a free place after ${FILLER_MAX} Normal users (expected a full licence)"
  return 1
}

run_init() {
  bash ./scripts/init.sh --yes >"${MCP_WORK}/$1.log" 2>&1
}

mcp_initialize_code() {
  local header="${MCP_WORK}/client-key-header" key
  [[ -s "${CLIENT_KEY_FILE}" ]] || {
    echo "no key file"; return 0
  }
  key=$(tr -d '\r\n' <"${CLIENT_KEY_FILE}")
  printf 'X-TheHive-Api-Key: %s\n' "${key}" >"${header}"
  chmod 600 "${header}"
  mcp_post "${header}" '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"'"${MCP_PROTOCOL_VERSION}"'","capabilities":{},"clientInfo":{"name":"testing-stack-tests","version":"1"}}}'
}

check_full_licence() {
  local code failed=0 warnings
  rm -f "${CLIENT_KEY_FILE}"
  run_init init-full
  code=$?
  [[ "${code}" == 0 ]] || {
    error "full licence, no UI account, then scripts/init.sh --yes -> exit ${code} (expected 0)"
    tail -20 "${MCP_WORK}/init-full.log" >&2
    failed=1
  }
  grep -qF 'Environment initialized successfully' "${MCP_WORK}/init-full.log" || {
    error "full licence, then scripts/init.sh --yes: no end message 'Environment initialized successfully' (expected init.sh to complete)"
    failed=1
  }
  warnings=$(grep -F '[!]' "${MCP_WORK}/init-full.log" || true)
  grep -F "${UI_LOGIN}" <<<"${warnings}" | grep -i 'licen' >/dev/null || {
    error "full licence, then scripts/init.sh --yes: no warning that names ${UI_LOGIN} and the licence"
    failed=1
  }
  code=$(user_id "${UI_LOGIN}") || code=""
  [[ -z "${code}" ]] || {
    error "full licence, then scripts/init.sh --yes: ${UI_LOGIN} exists (expected no UI account)"
    failed=1
  }
  code=$(mcp_initialize_code)
  [[ "${code}" == "200" ]] || {
    error "full licence, then MCP initialize with the key of ${CLIENT_KEY_FILE} -> ${code} (expected HTTP 200)"
    failed=1
  }
  [[ "${failed}" == 0 ]] && success "full licence: init.sh warns, skips ${UI_LOGIN}, and the MCP endpoint works"
  return "${failed}"
}

check_ui_account_back() {
  local login got
  for login in "${FILLERS[@]}"; do
    delete_user "${login}" || return 1
  done
  FILLERS=()
  run_init init-free || {
    error "a free place again, then scripts/init.sh --yes failed"
    tail -20 "${MCP_WORK}/init-free.log" >&2
    return 1
  }
  got=$(thehive_admin 200 GET "/api/v1/user/${UI_LOGIN}" 2>/dev/null \
    | jq -r '[.type // "-", .organisation // "-", .profile // "-"] | join(" ")' 2>/dev/null) || got=""
  [[ "${got}" == "Normal demo analyst" ]] || {
    error "a free place again, then init.sh: ${UI_LOGIN} -> '${got:-no user}' (expected 'Normal demo analyst')"
    return 1
  }
  success "a free place again: init.sh creates ${UI_LOGIN}"
}

# shellcheck disable=SC2329
cleanup_fillers() {
  local login
  for login in "${FILLERS[@]}"; do
    delete_user "${login}" 2>/dev/null || true
  done
  rm -rf "${MCP_WORK}"
}

main() {
  info "=== Second init.sh run with a full trial licence ==="
  check_prerequisites
  trap cleanup_fillers EXIT
  local failed=0
  delete_user "${UI_LOGIN}" || exit 1
  fill_licence || exit 1
  check_full_licence || failed=1
  check_ui_account_back || failed=1
  if [[ "${failed}" == 0 ]]; then
    success "=== Full licence test PASSED ==="
  else
    error "=== Full licence test FAILED ==="
  fi
  exit "${failed}"
}

main
