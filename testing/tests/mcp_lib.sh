#!/usr/bin/env bash

MCP_URL="${MCP_URL:-https://127.0.0.1/mcp}"
THEHIVE_URL="${THEHIVE_URL:-https://127.0.0.1/thehive}"
read -r -a CURL_ARGS <<<"${CURL_OPTS:--sk --connect-timeout 5 --max-time 60}"
ADMIN_USER="${ADMIN_USER:-admin@thehive.local}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-secret}"
MCP_PROTOCOL_VERSION="2025-06-18"

info() { echo "[INFO] $1" >&2; }
success() { echo "[SUCCESS] $1" >&2; }
error() { echo "[ERROR] $1" >&2; }

MCP_WORK=$(mktemp -d)
chmod 700 "${MCP_WORK}"
trap 'rm -rf "${MCP_WORK}"' EXIT

curl_api() { curl "${CURL_ARGS[@]}" "$@"; }

check_prerequisites() {
  for cmd in curl jq docker; do
    command -v "${cmd}" >/dev/null 2>&1 || {
      error "${cmd} not found"; exit 1
    }
  done
}

thehive_admin() {
  local expected=$1 method=$2 endpoint=$3 data=${4:-} code
  local args=(-o "${MCP_WORK}/admin.json" -w '%{http_code}' -X "${method}" "${THEHIVE_URL}${endpoint}"
    -u "${ADMIN_USER}:${ADMIN_PASSWORD}" -H 'Content-Type: application/json')
  [[ -n "${data}" ]] && args+=(-d "${data}")
  code=$(curl_api "${args[@]}" 2>/dev/null) || true
  if [[ "${code}" == "${expected}" ]]; then
    cat "${MCP_WORK}/admin.json"
    return 0
  fi
  error "${method} ${endpoint} as ${ADMIN_USER} -> HTTP ${code:-000} (expected ${expected})"
  return 1
}

thehive_key() {
  local headers=$1 method=$2 endpoint=$3 data=${4:-}
  local args=(-X "${method}" "${THEHIVE_URL}${endpoint}" -H "@${headers}" -H 'Content-Type: application/json')
  [[ -n "${data}" ]] && args+=(-d "${data}")
  curl_api "${args[@]}" 2>/dev/null
}

TEST_ORG="${TEST_ORG:-demo}"

key_file() {
  local login=$1 file key
  key=$(thehive_admin 200 POST "/api/v1/user/${login}/key/renew") || return 1
  file="${MCP_WORK}/key-${login}"
  printf 'Authorization: Bearer %s\n' "${key}" >"${file}"
  chmod 600 "${file}"
  echo "${file}"
}

analyst_key_file() {
  local login=$1
  thehive_admin 200 GET "/api/v1/user/${login}" >/dev/null 2>&1 \
    || thehive_admin 201 POST /api/v1/user \
      '{"login":"'"${login}"'","name":"'"${login}"'","type":"Service","profile":"analyst","organisation":"'"${TEST_ORG}"'"}' >/dev/null \
    || return 1
  key_file "${login}"
}

unknown_key_file() {
  local file="${MCP_WORK}/key-unknown"
  printf 'Authorization: Bearer %s\n' "0000000000000000000000000000dead" >"${file}"
  echo "${file}"
}

mcp_post() {
  local headers=$1 message=$2 session=${3:-} code
  local args=(-X POST "${MCP_URL}" -H 'Content-Type: application/json'
    -H 'Accept: application/json, text/event-stream' -H "MCP-Protocol-Version: ${MCP_PROTOCOL_VERSION}"
    -D "${MCP_WORK}/head.txt" -o "${MCP_WORK}/body.txt" -w '%{http_code}' -d "${message}")
  [[ -n "${headers}" ]] && args+=(-H "@${headers}")
  [[ -n "${session}" ]] && args+=(-H "Mcp-Session-Id: ${session}")
  code=$(curl_api "${args[@]}" 2>/dev/null) || true
  sed -n 's/^[Mm]cp-[Ss]ession-[Ii]d: \([^[:space:]]*\).*/\1/p' "${MCP_WORK}/head.txt" >"${MCP_WORK}/sessions" 2>/dev/null || true
  sed -n '$p' "${MCP_WORK}/sessions" >"${MCP_WORK}/session"
  if grep -q '^data: ' "${MCP_WORK}/body.txt" 2>/dev/null; then
    sed -n 's/^data: //p' "${MCP_WORK}/body.txt" >"${MCP_WORK}/data.txt"
    sed -n '$p' "${MCP_WORK}/data.txt" >"${MCP_WORK}/answer.json"
  else
    cp "${MCP_WORK}/body.txt" "${MCP_WORK}/answer.json" 2>/dev/null || : >"${MCP_WORK}/answer.json"
  fi
  echo "${code:-000}"
}

mcp_session() {
  local headers=$1 code session
  code=$(mcp_post "${headers}" '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"'"${MCP_PROTOCOL_VERSION}"'","capabilities":{},"clientInfo":{"name":"testing-stack-tests","version":"1"}}}')
  if [[ "${code}" != "200" ]]; then
    error "MCP initialize -> HTTP ${code} (expected 200)"
    head -c 300 "${MCP_WORK}/body.txt" >&2 2>/dev/null || true
    return 1
  fi
  session=$(cat "${MCP_WORK}/session")
  mcp_post "${headers}" '{"jsonrpc":"2.0","method":"notifications/initialized"}' "${session}" >/dev/null
  echo "${session}"
}

mcp_tool() {
  local headers=$1 session=$2 tool=$3 arguments=$4 code
  code=$(mcp_post "${headers}" '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"'"${tool}"'","arguments":'"${arguments}"'}}' "${session}")
  [[ "${code}" == "200" ]] || {
    error "MCP tools/call ${tool} -> HTTP ${code} (expected 200)"; return 1
  }
  jq -r '[.result.content[]? | select(.type == "text") | .text] | join("\n")' "${MCP_WORK}/answer.json"
}

tool_outcome_with() {
  local headers=$1 session
  session=$(mcp_session "${headers}") || {
    echo "no-session"; return 0
  }
  mcp_tool "${headers}" "${session}" "$2" "$3" >/dev/null || {
    echo "http-error"; return 0
  }
  jq -r 'if .error != null or .result.isError == true then "refused" else "ok" end' "${MCP_WORK}/answer.json" 2>/dev/null \
    || echo "unreadable"
}

write_search_only_permissions() {
  cat >"$1" <<'_EOF_'
version: "1.0"
permissions:
  tools:
    search-entities:
      allowed: true
    get-resource:
      allowed: false
    manage-entities:
      allowed: false
    execute-automation:
      allowed: false
  analyzers:
    mode: "allow_list"
    allowed: []
  responders:
    mode: "allow_list"
    allowed: []
_EOF_
}

case_count() {
  local headers=$1 title=$2
  thehive_key "${headers}" POST /api/v1/query \
    '{"query":[{"_name":"listCase"},{"_name":"filter","_eq":{"_field":"title","_value":"'"${title}"'"}},{"_name":"count"}]}' \
    >"${MCP_WORK}/count.json" || true
  jq -r 'if type == "number" then . else "error" end' "${MCP_WORK}/count.json" 2>/dev/null || echo error
}

hold_streams() {
  local count=$1 headers=$2 session _
  for _ in $(seq 1 "${count}"); do
    session=$(mcp_session "${headers}") || return 1
    curl -sk --max-time 30 -o /dev/null "${MCP_URL}" -H "@${headers}" -H 'Accept: text/event-stream' \
      -H "Mcp-Session-Id: ${session}" -H "MCP-Protocol-Version: ${MCP_PROTOCOL_VERSION}" &
    echo $! >>"${MCP_WORK}/holders"
  done
  sleep 3
}

release_streams() {
  local pid
  [[ -f "${MCP_WORK}/holders" ]] || return 0
  while IFS= read -r pid; do
    kill "${pid}" 2>/dev/null || true
  done <"${MCP_WORK}/holders"
  rm -f "${MCP_WORK}/holders"
  sleep 1
}
