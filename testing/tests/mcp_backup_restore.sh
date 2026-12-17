#!/usr/bin/env bash

set -uo pipefail

# shellcheck source=testing/tests/mcp_lib.sh
source "$(dirname "$0")/mcp_lib.sh"

SOURCE=$(git rev-parse --show-toplevel)
COPY="${MCP_WORK}/stack"
STACK="${COPY}/testing"
RUN_ID="$(date +%s)-$$"
PERMISSIONS_FILE="mcp-backup-search-only-${RUN_ID}.yaml"
CLIENT_KEY_FILE="thehive-mcp/secret/analyst-mcp-api-key"
export COMPOSE_PROJECT_NAME="mcp-backup-test"

# shellcheck disable=SC2329
cleanup() {
  [[ -d "${STACK}" ]] && (cd "${STACK}" && docker compose down -v >/dev/null 2>&1)
  rm -rf "${MCP_WORK}"
}
trap cleanup EXIT

copy_stack() {
  mkdir -p "${COPY}"
  (cd "${SOURCE}" && git ls-files -z --cached --others --exclude-standard -- testing versions.env) \
    | (cd "${SOURCE}" && rsync -a --from0 --files-from=- ./ "${COPY}/")
}

in_stack() {
  local log=$1
  shift
  (cd "${STACK}" && "$@") >"${MCP_WORK}/${log}.log" 2>&1
}

check_backup_restore() {
  local failed=0 backup key outcome
  local search='{"entity-type":"case","limit":1}' resource='{"uri":"hive://config/permissions"}'
  copy_stack
  in_stack init bash ./scripts/init.sh --yes || {
    error "scripts/init.sh --yes failed"
    tail -20 "${MCP_WORK}/init.log" >&2
    return 1
  }
  mkdir -p "${STACK}/thehive-mcp/config"
  write_search_only_permissions "${STACK}/thehive-mcp/config/${PERMISSIONS_FILE}"
  cp -p "${STACK}/thehive-mcp/config/${PERMISSIONS_FILE}" "${MCP_WORK}/permissions.saved"
  grep -v '^thehivemcp_permissions=' "${STACK}/.env" >"${MCP_WORK}/env.new"
  echo "thehivemcp_permissions=/app/config/${PERMISSIONS_FILE}" >>"${MCP_WORK}/env.new"
  cat "${MCP_WORK}/env.new" >"${STACK}/.env"
  in_stack up1 docker compose up -d --wait --wait-timeout 600 || {
    error "the stack with permissions file ${PERMISSIONS_FILE} does not start"
    tail -40 "${MCP_WORK}/up1.log" >&2; return 1
  }

  in_stack backup bash ./scripts/backup.sh . "${MCP_WORK}/backup" || {
    error "scripts/backup.sh failed"
    tail -20 "${MCP_WORK}/backup.log" >&2
    return 1
  }
  backup=$(find "${MCP_WORK}/backup" -mindepth 1 -maxdepth 1 -type d | head -1)
  [[ -n "${backup}" ]] || {
    error "scripts/backup.sh made no backup folder in ${MCP_WORK}/backup"; return 1
  }
  cp -p "${STACK}/${CLIENT_KEY_FILE}" "${MCP_WORK}/client-key.saved" 2>/dev/null || : >"${MCP_WORK}/client-key.saved"
  in_stack reset bash -c 'echo y | bash ./scripts/reset.sh' || {
    error "scripts/reset.sh failed"
    tail -20 "${MCP_WORK}/reset.log" >&2
    return 1
  }
  check_client_key_reset || failed=1
  rm -f "${STACK}"/thehive-mcp/config/*.yaml "${STACK}/${CLIENT_KEY_FILE}"
  in_stack restore bash ./scripts/restore.sh . "${backup}" || {
    error "scripts/restore.sh failed"
    tail -20 "${MCP_WORK}/restore.log" >&2
    return 1
  }

  if ! cmp -s "${MCP_WORK}/permissions.saved" "${STACK}/thehive-mcp/config/${PERMISSIONS_FILE}"; then
    error "after backup.sh, reset.sh and restore.sh, testing/thehive-mcp/config/${PERMISSIONS_FILE} is missing or different (expected the saved file)"
    failed=1
  fi
  if ! in_stack up2 docker compose up -d --wait --wait-timeout 600; then
    error "the restored stack does not start: docker compose up -d --wait failed (expected a healthy stack)"
    grep -iE 'unhealthy|error|exited' "${MCP_WORK}/up2.log" | tail -5 >&2
    return 1
  fi
  key=$(analyst_key_file mcp-backup@thehive.local) || return 1
  outcome=$(tool_outcome_with "${key}" search-entities "${search}")
  [[ "${outcome}" == "ok" ]] || {
    error "restored stack, permissions file ${PERMISSIONS_FILE}: search-entities -> '${outcome}' (expected 'ok')"
    failed=1
  }
  outcome=$(tool_outcome_with "${key}" get-resource "${resource}")
  [[ "${outcome}" == "refused" ]] || {
    error "restored stack, permissions file ${PERMISSIONS_FILE}: get-resource -> '${outcome}' (expected 'refused')"
    failed=1
  }
  check_client_key_restored || failed=1
  [[ "${failed}" == 0 ]] && success "the restored stack has the permissions file and its profile"
  return "${failed}"
}

check_client_key_reset() {
  [[ ! -e "${STACK}/${CLIENT_KEY_FILE}" ]] || {
    error "scripts/reset.sh on a stack with ${CLIENT_KEY_FILE} -> the file is still there (expected removed)"
    return 1
  }
  success "scripts/reset.sh removes ${CLIENT_KEY_FILE}"
}

check_client_key_restored() {
  local mode code key file="${STACK}/${CLIENT_KEY_FILE}"
  if [[ ! -s "${MCP_WORK}/client-key.saved" ]] || ! cmp -s "${MCP_WORK}/client-key.saved" "${file}"; then
    error "after backup.sh, reset.sh and restore.sh, ${CLIENT_KEY_FILE} is missing or different (expected the file of init.sh)"
    return 1
  fi
  mode=$(stat -c '%a' "${file}" 2>/dev/null || stat -f '%Lp' "${file}" 2>/dev/null)
  [[ "${mode}" == "600" ]] || {
    error "after restore.sh, mode of ${CLIENT_KEY_FILE} -> '${mode}' (expected 600)"; return 1
  }
  key=$(tr -d '\r\n' <"${file}")
  printf 'X-TheHive-Api-Key: %s\n' "${key}" >"${MCP_WORK}/client-header"
  chmod 600 "${MCP_WORK}/client-header"
  code=$(mcp_post "${MCP_WORK}/client-header" '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"'"${MCP_PROTOCOL_VERSION}"'","capabilities":{},"clientInfo":{"name":"testing-stack-tests","version":"1"}}}')
  [[ "${code}" == "200" ]] || {
    error "after restore.sh, MCP initialize with the key of ${CLIENT_KEY_FILE} -> HTTP ${code} (expected 200)"; return 1
  }
  success "the restore puts back ${CLIENT_KEY_FILE} with the mode 600, and its key works"
}

check_old_layout_backup_restore() {
  local old
  rm -rf "${STACK}/thehive-mcp"
  in_stack backup2 bash ./scripts/backup.sh . "${MCP_WORK}/backup-old" || {
    error "scripts/backup.sh of a stack with no thehive-mcp folder failed (expected success)"
    tail -20 "${MCP_WORK}/backup2.log" >&2
    return 1
  }
  old=$(find "${MCP_WORK}/backup-old" -mindepth 1 -maxdepth 1 -type d | head -1)
  [[ -n "${old}" ]] || {
    error "scripts/backup.sh made no backup folder in ${MCP_WORK}/backup-old"; return 1
  }
  in_stack reset2 bash -c 'echo y | bash ./scripts/reset.sh' || {
    error "scripts/reset.sh failed before the restore of a backup with no thehive-mcp folder"
    tail -20 "${MCP_WORK}/reset2.log" >&2
    return 1
  }
  in_stack restore2 bash ./scripts/restore.sh . "${old}" || {
    error "scripts/restore.sh of a backup with no thehive-mcp folder failed (expected success)"
    tail -20 "${MCP_WORK}/restore2.log" >&2
    return 1
  }
  success "a stack with no thehive-mcp folder backs up and restores"
}

main() {
  info "=== Backup and restore test of the MCP permissions files ==="
  check_prerequisites
  local running
  command -v rsync >/dev/null 2>&1 || {
    error "rsync not found"; exit 1
  }
  running=$(docker ps -q --filter publish=443)
  [[ -z "${running}" ]] || {
    error "a container publishes port 443: stop the running stack first"; exit 1
  }
  local failed=0
  check_backup_restore || failed=1
  check_old_layout_backup_restore || failed=1
  if [[ "${failed}" == 0 ]]; then
    success "=== Backup and restore test of the MCP permissions files PASSED ==="
    exit 0
  fi
  error "=== Backup and restore test of the MCP permissions files FAILED ==="
  exit 1
}

main
