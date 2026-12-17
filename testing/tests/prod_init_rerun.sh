#!/usr/bin/env bash

set -uo pipefail

STACKS=("$@")
[[ ${#STACKS[@]} -gt 0 ]] || STACKS=(prod1-thehive prod2-thehive prod1-cortex prod2-cortex prod1-thehive-flow prod2-thehive-flow)
SOURCE=$(git rev-parse --show-toplevel)
URL="https://127.0.0.1"
CURL_ARGS=(-sk --connect-timeout 5 --max-time 30)
THEHIVE_ADMIN="admin@thehive.local:secret"
CORTEX_USER="rerun-admin"
CORTEX_PASSWORD="rerun-secret"
DATA_TIMEOUT=180
INIT_TIMEOUT=120
STOP_TIMEOUT=60
UNSAFE_PASSWORD_LINE="elasticsearch_password = 'keep/th\\is&one'"
RUN_ID="$(date +%s)-$$"

info() { echo "[INFO] $1" >&2; }
success() { echo "[SUCCESS] $1" >&2; }
error() { echo "[ERROR] $1" >&2; }

WORK=$(mktemp -d)
chmod 700 "${WORK}"
CURRENT=""

# shellcheck disable=SC2329
cleanup() {
  [[ -n "${CURRENT}" && -d "${CURRENT}" ]] && (cd "${CURRENT}" && compose down -v >/dev/null 2>&1)
  rm -rf "${WORK}"
}
trap cleanup EXIT

curl_api() { curl "${CURL_ARGS[@]}" "$@"; }

compose() {
  COMPOSE_PROJECT_NAME="rerun-test-$(basename "${CURRENT}")" \
    docker compose -f docker-compose.yml -f "${WORK}/workstation.yml" "$@"
}

write_override() {
  case "$1" in
    *thehive)
      cat >"${WORK}/workstation.yml" <<'_EOF_'
services:
  cassandra:
    environment:
      - MAX_HEAP_SIZE=1G
      - HEAP_NEWSIZE=256M
  elasticsearch:
    environment:
      - ES_JAVA_OPTS=-Xms1G -Xmx1G
  thehive:
    environment:
      - JAVA_OPTS=-Xms1G -Xmx1G -XX:MaxMetaspaceSize=400m -XX:ReservedCodeCacheSize=400m
_EOF_
      ;;
    *cortex)
      : >"${CURRENT}/no-docker-socket"
      cat >"${WORK}/workstation.yml" <<'_EOF_'
services:
  elasticsearch:
    environment:
      - ES_JAVA_OPTS=-Xms1G -Xmx1G
  cortex:
    environment:
      - JAVA_OPTS=-Xms1G -Xmx1G -XX:MaxMetaspaceSize=400m -XX:ReservedCodeCacheSize=250m
    volumes:
      - ./no-docker-socket:/var/run/docker.sock
_EOF_
      ;;
    *thehive-flow)
      printf 'services: {}\n' >"${WORK}/workstation.yml"
      ;;
    *) return 1 ;;
  esac
}

copy_stack() {
  mkdir -p "${WORK}/root"
  (cd "${SOURCE}" && git ls-files -z --cached --others --exclude-standard -- "$1" versions.env) \
    | (cd "${SOURCE}" && rsync -a --from0 --files-from=- ./ "${WORK}/root/")
  CURRENT="${WORK}/root/$1"
}

run_limited() {
  local limit=$1 pid i
  shift
  set -m
  "$@" &
  pid=$!
  set +m
  for ((i = 0; i < limit; i++)); do
    kill -0 "${pid}" 2>/dev/null || {
      wait "${pid}"
      return
    }
    sleep 1
  done
  kill -TERM -- "-${pid}" 2>/dev/null
  wait "${pid}" 2>/dev/null
  for ((i = 0; i < STOP_TIMEOUT; i++)); do
    kill -0 -- "-${pid}" 2>/dev/null || return 124
    sleep 1
  done
  kill -KILL -- "-${pid}" 2>/dev/null
  return 124
}

run_init() {
  (cd "${CURRENT}" && run_limited "${INIT_TIMEOUT}" env SERVICE_HOSTNAME=localhost \
    COMPOSE_PROJECT_NAME="rerun-test-$(basename "${CURRENT}")" COMPOSE_FILE="docker-compose.yml:${WORK}/workstation.yml" \
    FLOW_THEHIVE_URL=http://thehive.invalid:9000 bash ./scripts/init.sh --yes) >"${WORK}/$1.log" 2>&1
}

index_file() {
  case "$1" in
    *thehive) echo "${CURRENT}/thehive/config/index.conf" ;;
    *) echo "${CURRENT}/cortex/config/index.conf" ;;
  esac
}

start() {
  (cd "${CURRENT}" && compose up -d --wait --wait-timeout 600) >"${WORK}/$1.log" 2>&1
}

password_line() {
  grep -E '^elasticsearch_password *=' "${CURRENT}/.env" 2>/dev/null | tail -1
}

data_code() {
  case "$1" in
    *thehive) thehive_org_code ;;
    *cortex) cortex_login_code ;;
    *) echo 000 ;;
  esac
}

wait_for_data() {
  local code now deadline
  now=$(date +%s)
  deadline=$((now + DATA_TIMEOUT))
  while :; do
    code=$(data_code "$1")
    now=$(date +%s)
    [[ "${code}" == "200" || "${now}" -ge "${deadline}" ]] && break
    sleep 3
  done
  echo "${code}"
}

thehive_org_code() {
  curl_api -o /dev/null -w '%{http_code}' -u "${THEHIVE_ADMIN}" "${URL}/api/v1/organisation/rerun-${RUN_ID}" \
    2>/dev/null || true
}

cortex_login_code() {
  curl_api -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
    -d '{"user":"'"${CORTEX_USER}"'","password":"'"${CORTEX_PASSWORD}"'"}' "${URL}/api/login" 2>/dev/null || true
}

add_data() {
  local code
  case "$1" in
    *thehive)
      code=$(curl_api -o "${WORK}/data.json" -w '%{http_code}' -u "${THEHIVE_ADMIN}" -H 'Content-Type: application/json' \
        -d '{"name":"rerun-'"${RUN_ID}"'","description":"Created by tests/prod_init_rerun.sh"}' \
        "${URL}/api/v1/organisation" 2>/dev/null) || true
      [[ "${code}" == "201" ]] || {
        error "$1: cannot create organisation rerun-${RUN_ID} -> HTTP ${code}"; return 1
      }
      ;;
    *cortex)
      curl_api -o /dev/null -X POST -H 'Content-Type: application/json' -d '{}' "${URL}/api/maintenance/migrate" \
        2>/dev/null || true
      code=$(curl_api -o "${WORK}/data.json" -w '%{http_code}' -H 'Content-Type: application/json' \
        -d '{"login":"'"${CORTEX_USER}"'","name":"'"${CORTEX_USER}"'","password":"'"${CORTEX_PASSWORD}"'","roles":["superadmin"],"organization":"cortex"}' \
        "${URL}/api/user" 2>/dev/null) || true
      [[ "${code}" == "201" ]] || {
        error "$1: cannot create the first Cortex user ${CORTEX_USER} -> HTTP ${code}"; return 1
      }
      ;;
    *) return 1 ;;
  esac
}

check_start_command() {
  local stack=$1 log="${WORK}/$1-init1.log" command found=0 failed=0
  while IFS= read -r command; do
    found=1
    [[ "${command}" == "docker compose up -d --wait"* ]] || {
      error "${stack}: scripts/init.sh --yes tells to run '${command}' (expected docker compose up -d --wait)"
      failed=1
    }
  done < <(grep -oE $'docker compose up[^\'"]*' "${log}" || true)
  [[ "${found}" == 1 ]] || {
    error "${stack}: the output of scripts/init.sh --yes does not tell to run docker compose up -d --wait"
    failed=1
  }
  [[ "${failed}" == 0 ]] && success "${stack}: scripts/init.sh tells to run docker compose up -d --wait"
  return "${failed}"
}

flow_checks() {
  local stack=$1
  info "--- ${stack} ---"
  copy_stack "${stack}"
  write_override "${stack}"
  run_init "${stack}-init1" || {
    error "${stack}: first run of scripts/init.sh --yes failed"
    tail -20 "${WORK}/${stack}-init1.log" >&2; return 1
  }
  check_start_command "${stack}"
}

check_stack() {
  local failed=0
  case "$1" in
    *thehive-flow) flow_checks "$1" || failed=1 ;;
    *) stack_checks "$1" || failed=1 ;;
  esac
  (cd "${CURRENT}" && compose down -v >/dev/null 2>&1)
  rm -rf "${WORK:?}/root"
  CURRENT=""
  return "${failed}"
}

stack_checks() {
  local stack=$1 before after code failed=0 service
  info "--- ${stack} ---"
  copy_stack "${stack}"
  write_override "${stack}" || {
    error "${stack}: not a prod stack of TheHive or Cortex"; return 1
  }
  run_init "${stack}-init1" || {
    error "${stack}: first run of scripts/init.sh --yes failed"
    tail -20 "${WORK}/${stack}-init1.log" >&2; return 1
  }
  check_start_command "${stack}" || failed=1
  start "${stack}-up1" || {
    error "${stack}: the new stack does not start"
    tail -40 "${WORK}/${stack}-up1.log" >&2; return 1
  }
  add_data "${stack}" || return 1
  before=$(password_line)

  run_init "${stack}-init2"
  code=$?
  if [[ "${code}" == 124 ]]; then
    error "${stack}: second run of scripts/init.sh --yes did not end within ${INIT_TIMEOUT} s (expected an end)"
    failed=1
  elif [[ "${code}" != 0 ]]; then
    error "${stack}: second run of scripts/init.sh --yes -> exit ${code} (expected 0)"
    tail -20 "${WORK}/${stack}-init2.log" >&2
    failed=1
  fi
  after=$(password_line)
  if [[ -z "${before}" || "${before}" != "${after}" ]]; then
    error "${stack}: after a second init.sh, the elasticsearch_password line of .env changed (expected unchanged)"
    failed=1
  fi
  if ! start "${stack}-up2"; then
    error "${stack}: docker compose up -d --wait after a second init.sh failed (expected a healthy stack)"
    grep -iE 'unhealthy|error|exited' "${WORK}/${stack}-up2.log" | tail -5 >&2
    failed=1
  fi
  case "${stack}" in *thehive) service=thehive ;; *) service=cortex ;; esac
  if ! (cd "${CURRENT}" && compose restart "${service}") >"${WORK}/${stack}-restart.log" 2>&1; then
    error "${stack}: docker compose restart ${service} after a second init.sh failed (expected a restart)"
    failed=1
  fi
  code=$(wait_for_data "${stack}")
  [[ "${code}" == "200" ]] || {
    case "${stack}" in
      *thehive) error "${stack}: after a second init.sh and a restart, organisation rerun-${RUN_ID} as ${THEHIVE_ADMIN%%:*} -> HTTP ${code} (expected 200)" ;;
      *) error "${stack}: after a second init.sh and a restart, Cortex login as ${CORTEX_USER} -> HTTP ${code} (expected 200)" ;;
    esac
    failed=1
  }
  check_unsafe_password "${stack}" || failed=1
  [[ "${failed}" == 0 ]] && success "${stack}: a second init.sh keeps elasticsearch_password and the data"
  return "${failed}"
}

check_unsafe_password() {
  local stack=$1 index code
  index=$(index_file "${stack}")
  grep -vE '^elasticsearch_password *=' "${CURRENT}/.env" >"${WORK}/env.unsafe"
  printf '%s\n' "${UNSAFE_PASSWORD_LINE}" >>"${WORK}/env.unsafe"
  cat "${WORK}/env.unsafe" >"${CURRENT}/.env"
  cp -p "${index}" "${WORK}/index.before"
  run_init "${stack}-init3"
  code=$?
  if [[ "${code}" == 0 || "${code}" == 124 ]]; then
    error "${stack}: elasticsearch_password with '/', '&' and a backslash, then init.sh -> exit ${code} (expected a stop with an error)"
    return 1
  fi
  grep -q 'elasticsearch_password' "${WORK}/${stack}-init3.log" || {
    error "${stack}: init.sh stops on elasticsearch_password with '/', '&' and a backslash, but its output does not name the key"
    return 1
  }
  if ! cmp -s "${WORK}/env.unsafe" "${CURRENT}/.env" || ! cmp -s "${WORK}/index.before" "${index}"; then
    error "${stack}: init.sh stops on elasticsearch_password with '/', '&' and a backslash, but .env or index.conf changed (expected unchanged)"
    return 1
  fi
  success "${stack}: init.sh stops on elasticsearch_password with '/', '&' and a backslash, and changes no file"
}

main() {
  info "=== Second init.sh run on the prod stacks: ${STACKS[*]} ==="
  local failed=0 stack running
  for cmd in curl docker rsync git; do
    command -v "${cmd}" >/dev/null 2>&1 || {
      error "${cmd} not found"; exit 1
    }
  done
  running=$(docker ps -q --filter publish=443)
  [[ -z "${running}" ]] || {
    error "a container publishes port 443: stop the running stack first"; exit 1
  }
  for stack in "${STACKS[@]}"; do
    check_stack "${stack}" || failed=1
  done
  if [[ "${failed}" == 0 ]]; then
    success "=== Second init.sh run on the prod stacks PASSED ==="
  else
    error "=== Second init.sh run on the prod stacks FAILED ==="
  fi
  exit "${failed}"
}

main
