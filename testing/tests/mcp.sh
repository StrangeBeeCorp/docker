#!/usr/bin/env bash

set -uo pipefail

# shellcheck source=testing/tests/mcp_lib.sh
source "$(dirname "$0")/mcp_lib.sh"

MCP_IMAGE="ghcr.io/strangebeecorp/thehivemcp/thehivemcp"
ANALYZER="${ANALYZER:-TestAnalyzer}"
RUN_ID="$(date +%s)-$$"
CASE_TITLE="mcp-test-case-${RUN_ID}"
KEY_A=""
KEY_ADMIN=""

check_healthy() {
  local container status
  container=$(docker compose ps -q thehive-mcp 2>/dev/null) || true
  status=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "${container}" 2>/dev/null) || true
  [[ "${status}" == "healthy" ]] || {
    error "thehive-mcp health is '${status}' (expected 'healthy')"; return 1
  }
  success "thehive-mcp is healthy"
}

check_container_name() {
  local container name
  container=$(docker compose ps -q thehive-mcp 2>/dev/null) || true
  name=$(docker inspect --format '{{.Name}}' "${container}" 2>/dev/null) || true
  [[ "${name}" == "/thehive-mcp" ]] || {
    error "the container of the thehive-mcp service has the name '${name#/}' (expected 'thehive-mcp')"; return 1
  }
  success "the container of the thehive-mcp service has the name thehive-mcp"
}

check_image() {
  local pinned image
  pinned=$(sed -n "s/^thehivemcp_image_version = '\(.*\)'$/\1/p" ../versions.env)
  [[ -n "${pinned}" ]] || {
    error "versions.env pins no thehivemcp_image_version"; return 1
  }
  image=$(docker compose images --format json thehive-mcp 2>/dev/null | jq -r '.[0] | "\(.Repository):\(.Tag)"')
  [[ "${image}" == "${MCP_IMAGE}:${pinned}" ]] \
    || {
      error "thehive-mcp runs '${image}' (expected '${MCP_IMAGE}:${pinned}')"; return 1
    }
  success "thehive-mcp runs ${image}"
}

check_no_published_port() {
  local published
  published=$(docker compose ps --format json thehive-mcp 2>/dev/null \
    | jq -rs '[.[] | (.Publishers // [])[] | select(.PublishedPort != 0) | "\(.URL):\(.PublishedPort)"] | join(" ")')
  [[ -z "${published}" ]] || {
    error "thehive-mcp publishes '${published}' on the host (expected nothing)"; return 1
  }
  success "thehive-mcp publishes no port on the host"
}

check_no_key_refused() {
  local code
  code=$(mcp_post "" '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"'"${MCP_PROTOCOL_VERSION}"'","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}')
  [[ "${code}" == "401" ]] || {
    error "initialize with no key -> HTTP ${code} (expected 401)"; return 1
  }
  success "initialize with no key -> HTTP 401"
}

check_unknown_key_refused() {
  local code unknown
  unknown=$(unknown_key_file)
  code=$(mcp_post "${unknown}" '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"'"${MCP_PROTOCOL_VERSION}"'","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}')
  [[ "${code}" == "401" ]] || {
    error "initialize with an unknown key -> HTTP ${code} (expected 401)"; return 1
  }
  success "initialize with an unknown key -> HTTP 401"
}

check_password_refused() {
  local code basic file="${MCP_WORK}/basic-admin"
  basic=$(printf '%s:%s' "${ADMIN_USER}" "${ADMIN_PASSWORD}" | base64) || true
  printf 'Authorization: Basic %s\n' "${basic}" >"${file}"
  code=$(mcp_post "${file}" '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"'"${MCP_PROTOCOL_VERSION}"'","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}')
  [[ "${code}" == "401" ]] || {
    error "initialize with the TheHive password of ${ADMIN_USER} (Basic) and no key -> HTTP ${code} (expected 401)"
    return 1
  }
  success "initialize with a TheHive password (Basic) and no key -> HTTP 401"
}

check_session_cookie_refused() {
  local code cookie file="${MCP_WORK}/cookie-admin"
  cookie=$(curl_api -o /dev/null -D - -H 'Content-Type: application/json' \
    -d '{"user":"'"${ADMIN_USER}"'","password":"'"${ADMIN_PASSWORD}"'"}' "${THEHIVE_URL}/api/v1/login" 2>/dev/null \
    | sed -n 's/^[Ss]et-[Cc]ookie: \([^;]*\).*/\1/p' | head -1) || true
  [[ -n "${cookie}" ]] || {
    error "TheHive login of ${ADMIN_USER} at ${THEHIVE_URL}/api/v1/login gave no session cookie"; return 1
  }
  printf 'Cookie: %s\n' "${cookie}" >"${file}"
  code=$(mcp_post "${file}" '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"'"${MCP_PROTOCOL_VERSION}"'","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}')
  [[ "${code}" == "401" ]] || {
    error "initialize with the TheHive session cookie of ${ADMIN_USER} and no key -> HTTP ${code} (expected 401)"
    return 1
  }
  success "initialize with a TheHive session cookie and no key -> HTTP 401"
}

check_tools_listed() {
  local headers session tools header_name failed=0
  for headers in "${KEY_A}" "${MCP_WORK}/key-a-x-header"; do
    header_name=$(cut -d: -f1 "${headers}")
    session=$(mcp_session "${headers}") || {
      failed=1; continue
    }
    mcp_post "${headers}" '{"jsonrpc":"2.0","id":3,"method":"tools/list"}' "${session}" >/dev/null
    tools=$(jq -r '[.result.tools[]?.name] | sort | join(",")' "${MCP_WORK}/answer.json" 2>/dev/null)
    if [[ "${tools}" == "execute-automation,get-resource,manage-entities,search-entities" ]]; then
      success "tools/list with ${header_name} -> ${tools}"
    else
      error "tools/list with ${header_name} -> '${tools}' (expected 'execute-automation,get-resource,manage-entities,search-entities')"
      failed=1
    fi
  done
  return "${failed}"
}

case_in_results() {
  jq -e --arg title "${CASE_TITLE}" '[.results[]? | select((.title // "" | gsub("\\[/?UNTRUSTED_DATA\\]"; "")) == $title)] | length > 0' <<<"$1" >/dev/null 2>&1
}

check_own_case_found() {
  local session text
  session=$(mcp_session "${KEY_A}") || return 1
  text=$(mcp_tool "${KEY_A}" "${session}" search-entities \
    '{"entity-type":"case","filters":{"_eq":{"_field":"title","_value":"'"${CASE_TITLE}"'"}}}') || return 1
  case_in_results "${text}" || {
    error "search of case '${CASE_TITLE}' with the key of its creator: not in the results of '${text:0:300}'"; return 1
  }
  success "the creator finds case '${CASE_TITLE}' through the MCP server"
}

check_other_org_case_hidden() {
  local session text is_error
  session=$(mcp_session "${KEY_ADMIN}") || return 1
  text=$(mcp_tool "${KEY_ADMIN}" "${session}" search-entities \
    '{"entity-type":"case","filters":{"_eq":{"_field":"title","_value":"'"${CASE_TITLE}"'"}}}') || return 1
  is_error=$(jq -r '.result.isError // false' "${MCP_WORK}/answer.json" 2>/dev/null)
  [[ "${is_error}" == "false" ]] || {
    error "search with the key of the admin organisation failed: '${text:0:300}' (expected a result)"; return 1
  }
  jq -e --arg title "${CASE_TITLE}" '.count == 0 and ([.results[]? | select((.title // "" | gsub("\\[/?UNTRUSTED_DATA\\]"; "")) == $title)] | length == 0)' \
    <<<"${text}" >/dev/null 2>&1 || {
      error "search of case '${CASE_TITLE}' with the key of another organisation: the case is in '${text:0:300}' (expected count 0 and no result)"
      return 1
    }
  success "another organisation does not see case '${CASE_TITLE}' through the MCP server"
}

direct_search_without_key() {
  docker compose exec -T nginx sh -s "$1" "${MCP_PROTOCOL_VERSION}" <<'_EOF_'
url=http://thehive-mcp:8082/mcp
title=$1
version=$2
post() {
  if [ -n "${session:-}" ]; then
    curl -s --connect-timeout 5 --max-time 30 -D /tmp/mcp-head -o /tmp/mcp-body -w '%{http_code}' -X POST "${url}" \
      -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
      -H "MCP-Protocol-Version: ${version}" -H "Mcp-Session-Id: ${session}" -d "$1"
  else
    curl -s --connect-timeout 5 --max-time 30 -D /tmp/mcp-head -o /tmp/mcp-body -w '%{http_code}' -X POST "${url}" \
      -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
      -H "MCP-Protocol-Version: ${version}" -d "$1"
  fi
}
answer() {
  if grep -q '^data: ' /tmp/mcp-body; then sed -n 's/^data: //p' /tmp/mcp-body | sed -n '$p'; else cat /tmp/mcp-body; fi
}
session=""
code=$(post '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"'"${version}"'","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}')
if [ "${code}" != "200" ]; then
  echo "${code}"; answer; exit 0
fi
session=$(sed -n 's/^[Mm]cp-[Ss]ession-[Ii]d: \([^[:space:]]*\).*/\1/p' /tmp/mcp-head | sed -n '$p')
post '{"jsonrpc":"2.0","method":"notifications/initialized"}' >/dev/null
code=$(post '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search-entities","arguments":{"entity-type":"case","filters":{"_eq":{"_field":"title","_value":"'"${title}"'"}}}}}')
echo "${code}"
answer
_EOF_
}

check_no_server_credential() {
  local output code answer is_error
  output=$(direct_search_without_key "${CASE_TITLE}" 2>/dev/null) || true
  code=$(sed -n '1p' <<<"${output}")
  answer=$(sed '1d' <<<"${output}")
  [[ "${code}" == "200" ]] || {
    error "search with no key, straight to thehive-mcp:8082 -> HTTP ${code:-000} (expected 200 with a JSON-RPC error)"
    return 1
  }
  is_error=$(jq -r 'if .error != null or .result.isError == true then "error" else "result" end' <<<"${answer}" 2>/dev/null)
  [[ "${is_error}" == "error" ]] || {
    error "search with no key, straight to thehive-mcp:8082 -> '${is_error:-unreadable}' '${answer:0:300}' (expected an error: the MCP server has no TheHive credential of its own)"
    return 1
  }
  if grep -qF "${CASE_TITLE}" <<<"${answer}"; then
    error "search with no key, straight to thehive-mcp:8082: case '${CASE_TITLE}' is in the answer (expected absent)"
    return 1
  fi
  success "a search with no key, straight to the MCP server, gets an error and no case"
}

check_x_header_key_wins() {
  local both="${MCP_WORK}/key-both" session text
  cat "${MCP_WORK}/key-a-x-header" "${KEY_ADMIN}" >"${both}"
  chmod 600 "${both}"
  session=$(mcp_session "${both}") || return 1
  text=$(mcp_tool "${both}" "${session}" search-entities \
    '{"entity-type":"case","filters":{"_eq":{"_field":"title","_value":"'"${CASE_TITLE}"'"}}}') || return 1
  case_in_results "${text}" || {
    error "creator key in X-TheHive-Api-Key, admin key in Authorization: case '${CASE_TITLE}' not in the results of '${text:0:300}' (expected found)"
    return 1
  }
  success "with both headers, the MCP server acts with the key of X-TheHive-Api-Key"
}

check_x_header_unknown_refused() {
  local both="${MCP_WORK}/key-unknown-x-valid-bearer" code
  printf 'X-TheHive-Api-Key: %s\n' "0000000000000000000000000000dead" >"${both}"
  cat "${KEY_A}" >>"${both}"
  chmod 600 "${both}"
  code=$(mcp_post "${both}" '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"'"${MCP_PROTOCOL_VERSION}"'","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}')
  [[ "${code}" == "401" ]] || {
    error "unknown key in X-TheHive-Api-Key, user key in Authorization: initialize -> HTTP ${code} (expected 401)"
    return 1
  }
  success "unknown key in X-TheHive-Api-Key, user key in Authorization: initialize -> HTTP 401"
}

check_thehive_url_ignored() {
  local headers="${MCP_WORK}/key-a-other-url" session text answer
  cat "${KEY_A}" >"${headers}"
  printf 'X-TheHive-Url: %s\n' "http://other.invalid:9000/thehive" >>"${headers}"
  chmod 600 "${headers}"
  session=$(mcp_session "${headers}") || return 1
  text=$(mcp_tool "${headers}" "${session}" search-entities \
    '{"entity-type":"case","filters":{"_eq":{"_field":"title","_value":"'"${CASE_TITLE}"'"}}}') || return 1
  case_in_results "${text}" || {
    answer=$(head -c 300 "${MCP_WORK}/answer.json" || true)
    error "creator key with X-TheHive-Url: http://other.invalid:9000/thehive: case '${CASE_TITLE}' not in the results of '${answer}' (expected found: the header has no effect)"
    return 1
  }
  success "with X-TheHive-Url set to another TheHive, the MCP server acts in the TheHive of the stack"
}

check_analyzer_run() {
  local case_id observable_id analyzer_id session status="" deadline now
  case_id=$(thehive_key "${KEY_A}" POST /api/v1/query \
    '{"query":[{"_name":"listCase"},{"_name":"filter","_eq":{"_field":"title","_value":"'"${CASE_TITLE}"'"}}]}' | jq -r '.[0]._id // empty')
  [[ -n "${case_id}" ]] || {
    error "case '${CASE_TITLE}' not found in TheHive"; return 1
  }
  observable_id=$(thehive_key "${KEY_A}" POST "/api/v1/case/${case_id}/observable" \
    '{"dataType":"domain","data":"example.com"}' | jq -r '.[0]._id // empty')
  [[ -n "${observable_id}" ]] || {
    error "cannot add an observable to case ${case_id}"; return 1
  }
  analyzer_id=$(thehive_key "${KEY_A}" GET "/api/connector/cortex/analyzer?range=all" \
    | jq -r --arg name "${ANALYZER}" '[.[] | select(.name | startswith($name))][0].id // empty')
  [[ -n "${analyzer_id}" ]] || {
    error "${ANALYZER} is not available in TheHive: run tests/cortex.sh first"; return 1
  }
  session=$(mcp_session "${KEY_A}") || return 1
  mcp_tool "${KEY_A}" "${session}" execute-automation \
    '{"operation":"run-analyzer","analyzer-id":"'"${analyzer_id}"'","observable-id":"'"${observable_id}"'"}' >/dev/null || return 1
  now=$(date +%s)
  deadline=$((now + 300))
  while [[ "${now}" -lt "${deadline}" ]]; do
    status=$(thehive_key "${KEY_A}" POST /api/v1/query \
      '{"query":[{"_name":"getObservable","idOrName":"'"${observable_id}"'"},{"_name":"jobs"}]}' | jq -r '.[0].status // empty')
    case "${status}" in Success | Failure) break ;; *) ;; esac
    sleep 5
    now=$(date +%s)
  done
  [[ "${status}" == "Success" ]] \
    || {
      error "${ANALYZER} job on observable ${observable_id}, started through the MCP server: status '${status:-none}' (expected 'Success')"; return 1
    }
  success "${ANALYZER} job started through the MCP server ended with Success"
}

check_connection_limit() {
  local code failed=0
  hold_streams 19 "${KEY_A}" || return 1
  code=$(mcp_post "" '{"jsonrpc":"2.0","id":1,"method":"ping"}')
  if [[ "${code}" == "503" ]]; then
    error "with 19 open connections, a 20th -> HTTP 503 (expected not 503)"
    failed=1
  fi
  hold_streams 1 "${KEY_A}" || {
    release_streams; return 1
  }
  code=$(mcp_post "" '{"jsonrpc":"2.0","id":1,"method":"ping"}')
  if [[ "${code}" != "503" ]]; then
    error "with 20 open connections, a 21st -> HTTP ${code} (expected 503)"
    failed=1
  fi
  release_streams
  [[ "${failed}" == 0 ]] && success "the MCP endpoint serves 20 connections from one address and refuses the 21st"
  return "${failed}"
}

check_thehive_version() {
  local version lowest
  version=$(thehive_admin 200 GET /api/v1/status | jq -r '.version // .versions.TheHive // empty' | cut -d- -f1)
  lowest=$(printf '%s\n%s\n' "5.5" "${version:-0}" | sort -V | head -1)
  [[ -n "${version}" ]] && [[ "${lowest}" == "5.5" ]] \
    || {
      error "TheHive version is '${version:-unknown}' (expected 5.5 or later)"; return 1
    }
  success "TheHive ${version} is 5.5 or later"
}

prepare() {
  KEY_A=$(analyst_key_file mcp-a@thehive.local) || return 1
  KEY_ADMIN=$(key_file "${ADMIN_USER}") || return 1
  sed 's/^Authorization: Bearer /X-TheHive-Api-Key: /' "${KEY_A}" >"${MCP_WORK}/key-a-x-header"
  thehive_key "${KEY_A}" POST /api/v1/case \
    '{"title":"'"${CASE_TITLE}"'","description":"Created by tests/mcp.sh"}' | jq -e '._id' >/dev/null \
    || {
      error "cannot create case '${CASE_TITLE}'"; return 1
    }
}

main() {
  info "=== TheHive MCP server test ==="
  check_prerequisites
  local failed=0
  prepare || {
    error "=== TheHive MCP server test FAILED (setup) ==="; exit 1
  }
  check_healthy || failed=1
  check_container_name || failed=1
  check_image || failed=1
  check_no_published_port || failed=1
  check_thehive_version || failed=1
  check_no_key_refused || failed=1
  check_unknown_key_refused || failed=1
  check_password_refused || failed=1
  check_session_cookie_refused || failed=1
  check_tools_listed || failed=1
  check_own_case_found || failed=1
  check_other_org_case_hidden || failed=1
  check_no_server_credential || failed=1
  check_x_header_key_wins || failed=1
  check_x_header_unknown_refused || failed=1
  check_thehive_url_ignored || failed=1
  check_analyzer_run || failed=1
  check_connection_limit || failed=1
  if [[ "${failed}" == 0 ]]; then
    success "=== TheHive MCP server test PASSED ==="
  else
    error "=== TheHive MCP server test FAILED ==="
  fi
  exit "${failed}"
}

main
