#!/usr/bin/env bash

set -uo pipefail

# shellcheck source=testing/tests/mcp_lib.sh
source "$(dirname "$0")/mcp_lib.sh"

RUN_ID="$(date +%s)-$$"
KEY_A=""
PERMISSIONS_DIR="./thehive-mcp/config"
PERMISSIONS_FILE="mcp-test-search-only-${RUN_ID}.yaml"
INVALID_FILE="mcp-test-invalid-${RUN_ID}.yaml"
UNREADABLE_FILE="mcp-test-mode-600-${RUN_ID}.yaml"
FOLDER_FILE="mcp-test-folder-700-${RUN_ID}.yaml"

cp -p ./.env "${MCP_WORK}/env.saved"
# shellcheck disable=SC2329
restore() {
  cp -p "${MCP_WORK}/env.saved" ./.env
  [[ -d "${PERMISSIONS_DIR}" ]] && chmod 755 "${PERMISSIONS_DIR}"
  rm -f "${PERMISSIONS_DIR}/${PERMISSIONS_FILE}" "${PERMISSIONS_DIR}/${INVALID_FILE}" "${PERMISSIONS_DIR}/${UNREADABLE_FILE}" \
    "${PERMISSIONS_DIR}/${FOLDER_FILE}"
  docker compose up -d --wait thehive-mcp >/dev/null 2>&1
  rm -rf "${MCP_WORK}"
}
trap restore EXIT

set_permissions() {
  grep -v '^thehivemcp_permissions=' ./.env >"${MCP_WORK}/env.new"
  [[ -n "$1" ]] && echo "thehivemcp_permissions=$1" >>"${MCP_WORK}/env.new"
  cat "${MCP_WORK}/env.new" >./.env
}

create_case_through_mcp() {
  local session
  session=$(mcp_session "${KEY_A}") || return 1
  mcp_tool "${KEY_A}" "${session}" manage-entities \
    '{"operation":"create","entity-type":"case","entity-data":{"title":"'"$1"'","description":"Created by tests/mcp_permissions.sh"}}' >/dev/null
}

tool_outcome() { tool_outcome_with "${KEY_A}" "$1" "$2"; }

restart_with() {
  set_permissions "$1"
  docker compose up -d --wait --wait-timeout 120 thehive-mcp >"${MCP_WORK}/up.log" 2>&1 || {
    error "thehive-mcp does not start with thehivemcp_permissions='$1'"; return 1
  }
}

check_default_read_only() {
  local title="mcp-test-read-only-${RUN_ID}" count
  set_permissions ""
  docker compose up -d --wait thehive-mcp >/dev/null 2>&1 || {
    error "thehive-mcp does not start with no thehivemcp_permissions"; return 1
  }
  create_case_through_mcp "${title}" || return 1
  count=$(case_count "${KEY_A}" "${title}")
  [[ "${count}" == "0" ]] \
    || {
      error "no thehivemcp_permissions: case '${title}' created through the MCP server, count ${count} (expected 0)"; return 1
    }
  success "no thehivemcp_permissions: the MCP server does not create a case"
}

check_explicit_read_only() {
  local title="mcp-test-explicit-read-only-${RUN_ID}" count
  restart_with read_only || return 1
  create_case_through_mcp "${title}" || return 1
  count=$(case_count "${KEY_A}" "${title}")
  [[ "${count}" == "0" ]] \
    || {
      error "thehivemcp_permissions=read_only: case '${title}' created through the MCP server, count ${count} (expected 0)"; return 1
    }
  success "thehivemcp_permissions=read_only: the MCP server does not create a case"
}

check_permissions_file() {
  local search='{"entity-type":"case","limit":1}' resource='{"uri":"hive://config/permissions"}' outcome
  [[ -d "${PERMISSIONS_DIR}" ]] || {
    error "the folder testing/thehive-mcp/config/ is missing (expected the folder of the permissions files)"; return 1
  }
  restart_with read_only || return 1
  outcome=$(tool_outcome get-resource "${resource}")
  [[ "${outcome}" == "ok" ]] || {
    error "thehivemcp_permissions=read_only: get-resource -> '${outcome}' (expected 'ok')"; return 1
  }
  write_search_only_permissions "${PERMISSIONS_DIR}/${PERMISSIONS_FILE}"
  restart_with "/app/config/${PERMISSIONS_FILE}" || return 1
  outcome=$(tool_outcome search-entities "${search}")
  [[ "${outcome}" == "ok" ]] || {
    error "permissions file ${PERMISSIONS_FILE}: search-entities -> '${outcome}' (expected 'ok')"; return 1
  }
  outcome=$(tool_outcome get-resource "${resource}")
  [[ "${outcome}" == "refused" ]] || {
    error "permissions file ${PERMISSIONS_FILE}: get-resource -> '${outcome}' (expected 'refused')"; return 1
  }
  success "permissions file ${PERMISSIONS_FILE}: the search works, and get-resource is refused"
}

check_missing_permissions_file() {
  local missing="/app/config/mcp-test-missing-${RUN_ID}.yaml"
  set_permissions "${missing}"
  if docker compose up -d --wait --wait-timeout 60 thehive-mcp >"${MCP_WORK}/up.log" 2>&1; then
    error "thehivemcp_permissions=${missing}: docker compose up -d --wait succeeded (expected a failure)"; return 1
  fi
  docker compose logs --no-color thehive-mcp >"${MCP_WORK}/mcp.log" 2>&1 || true
  grep -qF "${missing}" "${MCP_WORK}/mcp.log" || {
    error "thehivemcp_permissions=${missing}: the log of thehive-mcp does not name the file (expected the path)"; return 1
  }
  success "thehivemcp_permissions=${missing}: the start fails, and the log names the file"
}

expect_start_refused() {
  local value=$1 cause=$2 label=$3
  set_permissions "${value}"
  if docker compose up -d --wait --wait-timeout 60 thehive-mcp >"${MCP_WORK}/up.log" 2>&1; then
    error "${label}: docker compose up -d --wait succeeded (expected a failure)"; return 1
  fi
  docker compose logs --no-color thehive-mcp >"${MCP_WORK}/mcp.log" 2>&1 || true
  grep -qF "${value}" "${MCP_WORK}/mcp.log" || {
    error "${label}: the log of thehive-mcp does not name ${value} (expected the path)"; return 1
  }
  grep -qiF "${cause}" "${MCP_WORK}/mcp.log" || {
    error "${label}: the log of thehive-mcp does not give the cause '${cause}'"; return 1
  }
  success "${label}: the start fails, and the log names the file and '${cause}'"
}

check_invalid_permissions_file() {
  [[ -d "${PERMISSIONS_DIR}" ]] || {
    error "the folder testing/thehive-mcp/config/ is missing (expected the folder of the permissions files)"; return 1
  }
  printf 'version: "1.0"\npermissions: [search-entities\n' >"${PERMISSIONS_DIR}/${INVALID_FILE}"
  expect_start_refused "/app/config/${INVALID_FILE}" "failed to parse permissions file" \
    "permissions file ${INVALID_FILE} with bad YAML"
}

check_unreadable_permissions_file() {
  local system
  system=$(uname -s)
  if [[ "${system}" != "Linux" ]]; then
    info "mode 600 case skipped on ${system}: its bind mounts do not apply file modes"
    return 0
  fi
  [[ -d "${PERMISSIONS_DIR}" ]] || {
    error "the folder testing/thehive-mcp/config/ is missing (expected the folder of the permissions files)"; return 1
  }
  write_search_only_permissions "${PERMISSIONS_DIR}/${UNREADABLE_FILE}"
  chmod 600 "${PERMISSIONS_DIR}/${UNREADABLE_FILE}"
  expect_start_refused "/app/config/${UNREADABLE_FILE}" "permission denied" \
    "permissions file ${UNREADABLE_FILE} with mode 600"
}

check_unreadable_permissions_folder() {
  local system result
  system=$(uname -s)
  if [[ "${system}" != "Linux" ]]; then
    info "folder mode 700 case skipped on ${system}: its bind mounts do not apply folder modes"
    return 0
  fi
  [[ -d "${PERMISSIONS_DIR}" ]] || {
    error "the folder testing/thehive-mcp/config/ is missing (expected the folder of the permissions files)"; return 1
  }
  write_search_only_permissions "${PERMISSIONS_DIR}/${FOLDER_FILE}"
  chmod 700 "${PERMISSIONS_DIR}"
  expect_start_refused "/app/config/${FOLDER_FILE}" "permission denied" \
    "folder testing/thehive-mcp/config/ with mode 700"
  result=$?
  chmod 755 "${PERMISSIONS_DIR}"
  return "${result}"
}

check_admin_kept_by_init() {
  local title="mcp-test-admin-${RUN_ID}" kept count
  set_permissions admin
  bash ./scripts/init.sh --yes >"${MCP_WORK}/init.log" 2>&1 || {
    error "scripts/init.sh --yes failed"
    grep -E '/!\\|\[ERROR\]' "${MCP_WORK}/init.log" >&2 || true
    return 1
  }
  kept=$(sed -n 's/^thehivemcp_permissions=//p' ./.env | tail -1)
  [[ "${kept}" == "admin" ]] || {
    error "after init.sh, thehivemcp_permissions is '${kept}' (expected 'admin')"; return 1
  }
  docker compose up -d --wait thehive-mcp >/dev/null 2>&1 || {
    error "thehive-mcp does not start with thehivemcp_permissions=admin"; return 1
  }
  create_case_through_mcp "${title}" || return 1
  count=$(case_count "${KEY_A}" "${title}")
  [[ "${count}" == "1" ]] \
    || {
      error "thehivemcp_permissions=admin: case '${title}' created through the MCP server, count ${count} (expected 1)"; return 1
    }
  success "thehivemcp_permissions=admin is kept by init.sh, and the MCP server creates a case"
}

main() {
  info "=== TheHive MCP permission test ==="
  check_prerequisites
  local failed=0
  KEY_A=$(analyst_key_file mcp-a@thehive.local) || {
    error "=== TheHive MCP permission test FAILED (setup) ==="; exit 1
  }
  check_default_read_only || failed=1
  check_explicit_read_only || failed=1
  check_permissions_file || failed=1
  check_missing_permissions_file || failed=1
  check_invalid_permissions_file || failed=1
  check_unreadable_permissions_file || failed=1
  check_unreadable_permissions_folder || failed=1
  check_admin_kept_by_init || failed=1
  if [[ "${failed}" == 0 ]]; then
    success "=== TheHive MCP permission test PASSED ==="
  else
    error "=== TheHive MCP permission test FAILED ==="
  fi
  exit "${failed}"
}

main
