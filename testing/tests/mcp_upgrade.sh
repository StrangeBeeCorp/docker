#!/usr/bin/env bash

set -uo pipefail

# shellcheck source=testing/tests/mcp_lib.sh
source "$(dirname "$0")/mcp_lib.sh"

BASE_REF="${BASE_REF:-$(git merge-base HEAD origin/main)}"
SOURCE=$(git rev-parse --show-toplevel)
COPY="${MCP_WORK}/stack"

# shellcheck disable=SC2329
cleanup() {
  if [[ -d "${COPY}/testing" ]]; then
    (cd "${COPY}/testing" && docker compose down -v >/dev/null 2>&1)
    git -C "${SOURCE}" worktree remove --force "${COPY}" >/dev/null 2>&1
  fi
  rm -rf "${MCP_WORK}"
}
trap cleanup EXIT

start_stack() {
  (cd "${COPY}/testing" && bash ./scripts/init.sh --yes && docker compose up -d --wait --wait-timeout 600) \
    >"${MCP_WORK}/$1.log" 2>&1 || {
      error "$1: the stack does not start"
      tail -40 "${MCP_WORK}/$1.log" >&2; return 1
    }
}

check_upgrade() {
  local failed=0 changed key code session cert_before cert_after
  local running
  running=$(docker ps -q --filter name='^thehive$') || true
  [[ -n "${running}" ]] && {
    error "a stack with a thehive container runs: stop it first"; return 1
  }
  git -C "${SOURCE}" worktree add --detach "${COPY}" "${BASE_REF}" >/dev/null 2>&1 || {
    error "cannot check out ${BASE_REF}"; return 1
  }
  start_stack "before" || return 1
  cp -p "${COPY}/testing/.env" "${MCP_WORK}/env.before"
  cert_before=$(openssl x509 -noout -fingerprint -sha256 -in "${COPY}/testing/nginx/certs/server.crt" 2>/dev/null)

  (cd "${SOURCE}" && git ls-files -z --cached --others --exclude-standard) \
    | (cd "${SOURCE}" && rsync -a --from0 --files-from=- ./ "${COPY}/")
  start_stack "after" || return 1

  changed=""
  while IFS= read -r line; do
    case "${line}" in '' | '#'*) continue ;; *) ;; esac
    grep -qxF -- "${line}" "${COPY}/testing/.env" || {
      key=${line%%=*}
      changed="${changed} ${key%% *}"
    }
  done <"${MCP_WORK}/env.before"
  if [[ -n "${changed}" ]]; then
    error "after the upgrade, these .env values changed or went away:${changed} (expected none)"
    failed=1
  fi
  cert_after=$(openssl x509 -noout -fingerprint -sha256 -in "${COPY}/testing/nginx/certs/server.crt" 2>/dev/null)
  if [[ -z "${cert_before}" || "${cert_after}" != "${cert_before}" ]]; then
    error "after the upgrade, the certificate of nginx changed (expected the same SHA-256 fingerprint)"
    failed=1
  fi

  ADMIN_PASSWORD=secret
  key=$(key_file "${ADMIN_USER}") || return 1
  code=$(mcp_post "" '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"'"${MCP_PROTOCOL_VERSION}"'","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}')
  [[ "${code}" == "401" ]] || {
    error "after the upgrade, initialize with no key -> HTTP ${code} (expected 401)"
    failed=1
  }
  session=$(mcp_session "${key}") || failed=1
  [[ -n "${session:-}" ]] && success "after the upgrade, the MCP endpoint answers"
  return "${failed}"
}

main() {
  info "=== Testing stack upgrade test (${BASE_REF} -> this working tree) ==="
  check_prerequisites
  for cmd in rsync openssl; do
    command -v "${cmd}" >/dev/null 2>&1 || {
      error "${cmd} not found"; exit 1
    }
  done
  if check_upgrade; then
    success "=== Testing stack upgrade test PASSED ==="
    exit 0
  fi
  error "=== Testing stack upgrade test FAILED ==="
  exit 1
}

main
