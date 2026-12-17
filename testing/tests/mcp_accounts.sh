#!/usr/bin/env bash

set -uo pipefail

# shellcheck source=testing/tests/mcp_lib.sh
source "$(dirname "$0")/mcp_lib.sh"

ROOT_URL="${ROOT_URL:-https://127.0.0.1/}"
CLIENT_LOGIN="analyst-mcp@thehive.local"
UI_LOGIN="analyst@thehive.local"
UI_PASSWORD="secret"
CLIENT_KEY_FILE="./thehive-mcp/secret/analyst-mcp-api-key"
RUN_ID="$(date +%s)-$$"
CASE_TITLE="mcp-client-account-case-${RUN_ID}"

file_mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null; }

client_header_file() {
  local file="${MCP_WORK}/client-key-header" key
  [[ -s "${CLIENT_KEY_FILE}" ]] || return 1
  key=$(tr -d '\r\n' <"${CLIENT_KEY_FILE}")
  printf 'X-TheHive-Api-Key: %s\n' "${key}" >"${file}"
  chmod 600 "${file}"
  echo "${file}"
}

check_account() {
  local login=$1 type=$2 got
  got=$(thehive_admin 200 GET "/api/v1/user/${login}" 2>/dev/null \
    | jq -r '[.type // "-", .organisation // "-", .profile // "-"] | join(" ")' 2>/dev/null) || got=""
  [[ "${got}" == "${type} demo analyst" ]] || {
    error "GET /api/v1/user/${login} -> type, organisation, profile '${got:-no user}' (expected '${type} demo analyst')"
    return 1
  }
  success "${login} is a ${type} account of demo with the profile analyst"
}

check_client_key_accepted() {
  local header code
  header=$(client_header_file) || {
    error "${CLIENT_KEY_FILE} is missing or empty (expected the caller key of ${CLIENT_LOGIN})"; return 1
  }
  code=$(mcp_post "${header}" '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"'"${MCP_PROTOCOL_VERSION}"'","capabilities":{},"clientInfo":{"name":"testing-stack-tests","version":"1"}}}')
  [[ "${code}" == "200" ]] || {
    error "MCP initialize with the key of ${CLIENT_KEY_FILE} -> HTTP ${code} (expected 200)"; return 1
  }
  success "the MCP endpoint accepts the key of ${CLIENT_KEY_FILE}"
}

check_client_key_owner() {
  local header="${MCP_WORK}/client-bearer-header" login key
  [[ -s "${CLIENT_KEY_FILE}" ]] || {
    error "${CLIENT_KEY_FILE} is missing or empty (expected the caller key of ${CLIENT_LOGIN})"; return 1
  }
  key=$(tr -d '\r\n' <"${CLIENT_KEY_FILE}")
  printf 'Authorization: Bearer %s\n' "${key}" >"${header}"
  chmod 600 "${header}"
  login=$(thehive_key "${header}" GET /api/v1/user/current 2>/dev/null | jq -r '.login // empty' 2>/dev/null) || login=""
  [[ "${login}" == "${CLIENT_LOGIN}" ]] || {
    error "GET /api/v1/user/current with the key of ${CLIENT_KEY_FILE} -> login '${login:-none}' (expected ${CLIENT_LOGIN})"
    return 1
  }
  success "the key of ${CLIENT_KEY_FILE} is the key of ${CLIENT_LOGIN}"
}

check_ui_account_sees_client_case() {
  local header session count basic
  header=$(client_header_file) || {
    error "${CLIENT_KEY_FILE} is missing or empty (expected the caller key of ${CLIENT_LOGIN})"; return 1
  }
  session=$(mcp_session "${header}") || return 1
  mcp_tool "${header}" "${session}" manage-entities \
    '{"operation":"create","entity-type":"case","entity-data":{"title":"'"${CASE_TITLE}"'","description":"Created by tests/mcp_accounts.sh"}}' >/dev/null || return 1
  basic=$(printf '%s:%s' "${UI_LOGIN}" "${UI_PASSWORD}" | base64)
  printf 'Authorization: Basic %s\n' "${basic//$'\n'/}" >"${MCP_WORK}/ui-auth"
  chmod 600 "${MCP_WORK}/ui-auth"
  count=$(case_count "${MCP_WORK}/ui-auth" "${CASE_TITLE}")
  [[ "${count}" == "1" ]] || {
    error "case '${CASE_TITLE}' created through the MCP server with the client key, then a search as ${UI_LOGIN} / ${UI_PASSWORD} -> count '${count}' (expected 1)"
    return 1
  }
  success "${UI_LOGIN} logs in and finds the case that the client account created through the MCP server"
}

check_client_key_file_protected() {
  local mode failed=0
  mode=$(file_mode "${CLIENT_KEY_FILE}")
  [[ "${mode}" == "600" ]] || {
    error "mode of ${CLIENT_KEY_FILE} -> '${mode:-no file}' (expected 600)"
    failed=1
  }
  git check-ignore -q "${CLIENT_KEY_FILE}" || {
    error "git check-ignore ${CLIENT_KEY_FILE} -> not ignored (expected ignored)"
    failed=1
  }
  [[ "${failed}" == 0 ]] && success "${CLIENT_KEY_FILE} has the mode 600, and git ignores it"
  return "${failed}"
}

check_root_redirect() {
  local answer code location
  answer=$(curl_api -o /dev/null -w '%{http_code} %{redirect_url}' "${ROOT_URL}" 2>/dev/null) || answer="000"
  code=${answer%% *}
  location=${answer#* }
  [[ "${code}" == "302" && "${location}" =~ /thehive/?$ ]] || {
    error "GET ${ROOT_URL} -> HTTP ${code}, Location '${location}' (expected 302 to /thehive)"; return 1
  }
  success "GET ${ROOT_URL} -> HTTP 302 to /thehive"
}

main() {
  info "=== Accounts for MCP clients test ==="
  check_prerequisites
  local failed=0
  check_account "${CLIENT_LOGIN}" Service || failed=1
  check_account "${UI_LOGIN}" Normal || failed=1
  check_client_key_file_protected || failed=1
  check_client_key_accepted || failed=1
  check_client_key_owner || failed=1
  check_ui_account_sees_client_case || failed=1
  check_root_redirect || failed=1
  if [[ "${failed}" == 0 ]]; then
    success "=== Accounts for MCP clients test PASSED ==="
  else
    error "=== Accounts for MCP clients test FAILED ==="
  fi
  exit "${failed}"
}

main
