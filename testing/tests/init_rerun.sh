#!/usr/bin/env bash

set -uo pipefail

THEHIVE_URL="${THEHIVE_URL:-https://127.0.0.1/thehive}"
CORTEX_URL="${CORTEX_URL:-https://127.0.0.1/cortex}"
read -r -a CURL_ARGS <<<"${CURL_OPTS:--sk --connect-timeout 5 --max-time 30}"
THEHIVE_ADMIN_USER="admin@thehive.local"
THEHIVE_ADMIN_PASSWORD="secret"
CORTEX_ADMIN_USER="admin"
LOGIN_TIMEOUT=180
CERT="./nginx/certs/server.crt"
CERT_KEY="./nginx/certs/server.key"
FLOW_KEY_FILE="./thehive-flow/secret/thehive-api-key"

info() { echo "[INFO] $1" >&2; }
success() { echo "[SUCCESS] $1" >&2; }
error() { echo "[ERROR] $1" >&2; }

WORK=$(mktemp -d)
chmod 700 "${WORK}"
FILES_SAVED=0
CUSTOM_CERTS=0

# shellcheck disable=SC2329
cleanup() {
  [[ "${FILES_SAVED}" == 1 ]] && restore_files
  rm -rf "${WORK}"
}
trap cleanup EXIT

curl_api() { curl "${CURL_ARGS[@]}" "$@"; }

login_code() {
  case "$1" in
    thehive)
      curl_api -o /dev/null -w '%{http_code}' -u "${THEHIVE_ADMIN_USER}:${THEHIVE_ADMIN_PASSWORD}" \
        "${THEHIVE_URL}/api/v1/user/current" 2>/dev/null || true
      ;;
    cortex)
      curl_api -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d "@${WORK}/cortex-login.json" \
        "${CORTEX_URL}/api/login" 2>/dev/null || true
      ;;
    *) echo 000 ;;
  esac
}

wait_for_login() {
  local code now deadline
  now=$(date +%s)
  deadline=$((now + LOGIN_TIMEOUT))
  while :; do
    code=$(login_code "$1")
    now=$(date +%s)
    [[ "${code}" == "200" || "${now}" -ge "${deadline}" ]] && break
    sleep 3
  done
  echo "${code}"
}

check_init_succeeds() {
  local code=0
  bash ./scripts/init.sh --yes >"${WORK}/init.log" 2>&1 || code=$?
  [[ "${code}" == "0" ]] || {
    error "second run of scripts/init.sh --yes -> exit ${code} (expected 0)"
    grep -E '/!\\|\[ERROR\]' "${WORK}/init.log" >&2 || true
    return 1
  }
  success "second run of scripts/init.sh --yes -> exit 0"
}

check_env_kept() {
  local line key changed=""
  while IFS= read -r line; do
    case "${line}" in '' | '#'*) continue ;; *) ;; esac
    grep -qxF -- "${line}" ./.env || {
      key=${line%%=*}
      changed="${changed} ${key%% *}"
    }
  done <"${WORK}/env.before"
  [[ -z "${changed}" ]] || {
    error "after a second init.sh, these .env values changed or went away:${changed} (expected none)"; return 1
  }
  success "after a second init.sh, every .env value is unchanged"
}

check_thehive_login() {
  local code
  code=$(wait_for_login thehive)
  [[ "${code}" == "200" ]] || {
    error "TheHive login as ${THEHIVE_ADMIN_USER} after a second init.sh and a restart -> HTTP ${code} (expected 200)"; return 1
  }
  success "TheHive accepts ${THEHIVE_ADMIN_USER} after a second init.sh and a restart"
}

check_cortex_login() {
  local code
  code=$(wait_for_login cortex)
  [[ "${code}" == "200" ]] || {
    error "Cortex login as ${CORTEX_ADMIN_USER} after a second init.sh and a restart -> HTTP ${code} (expected 200)"; return 1
  }
  success "Cortex accepts ${CORTEX_ADMIN_USER} after a second init.sh and a restart"
}

save_files() {
  cp -p ./.env "${WORK}/env.good"
  cp -p ./thehive/config/index.conf "${WORK}/thehive-index.good"
  cp -p ./cortex/config/index.conf "${WORK}/cortex-index.good"
  cp -p "${CERT}" "${WORK}/cert.good"
  cp -p "${CERT_KEY}" "${WORK}/cert-key.good"
  FILES_SAVED=1
}

restore_files() {
  cat "${WORK}/env.good" >./.env
  cat "${WORK}/thehive-index.good" >./thehive/config/index.conf
  cat "${WORK}/cortex-index.good" >./cortex/config/index.conf
  cat "${WORK}/cert.good" >"${CERT}"
  cat "${WORK}/cert-key.good" >"${CERT_KEY}"
  if [[ "${CUSTOM_CERTS}" == 1 ]]; then
    rm -f ./certificates/server.crt ./certificates/server.key ./certificates/ca.pem ./nginx/certs/ca.pem
    CUSTOM_CERTS=0
  fi
  FILES_SAVED=0
}

cert_fingerprint() { openssl x509 -noout -fingerprint -sha256 -in "${CERT}" 2>/dev/null; }

cert_name() {
  openssl x509 -noout -subject -in "${CERT}" 2>/dev/null | sed -n 's/.*CN *= *\([^,/]*\).*/\1/p'
}

write_expired_certificate() {
  local dir="${WORK}/expired-ca"
  mkdir -p "${dir}"
  : >"${dir}/index.txt"
  echo 01 >"${dir}/serial"
  cat >"${dir}/ca.cnf" <<_EOF_
[ ca ]
default_ca = test_ca
[ test_ca ]
database = ${dir}/index.txt
serial = ${dir}/serial
new_certs_dir = ${dir}
default_md = sha256
policy = any
[ any ]
commonName = supplied
_EOF_
  openssl req -new -nodes -newkey rsa:2048 -keyout "$2" -out "${dir}/request.csr" -subj "/CN=$3" >/dev/null 2>&1 \
    && openssl ca -batch -selfsign -config "${dir}/ca.cnf" -keyfile "$2" -in "${dir}/request.csr" -out "$1" \
      -startdate 200101000000Z -enddate 200102000000Z -notext >/dev/null 2>&1
}

set_env_line() {
  grep -v "^$1=" ./.env >"${WORK}/env.edit"
  printf '%s\n' "$2" >>"${WORK}/env.edit"
  cat "${WORK}/env.edit" >./.env
}

env_line() { grep -E "^$1=" ./.env | head -n 1; }

check_init_output() {
  local endpoint
  endpoint="https://$(env_line nginx_server_name | cut -d= -f2- | tr -d "\"'")/mcp"
  grep -qF -- "${endpoint}" "${WORK}/init.log" || {
    error "the output of scripts/init.sh --yes does not give the MCP endpoint ${endpoint}"; return 1
  }
  success "the output of scripts/init.sh --yes gives the MCP endpoint ${endpoint}"
}

password_stops() {
  local label=$1 env_file=$2 log=$3 code failed=0
  save_files
  cat "${env_file}" >./.env
  bash ./scripts/init.sh --yes >"${log}" 2>&1
  code=$?
  if [[ "${code}" == 0 ]]; then
    error "${label}, then init.sh -> exit 0 (expected a stop with an error)"
    failed=1
  elif ! grep -q 'elasticsearch_password' "${log}"; then
    error "init.sh stops on ${label}, but its output does not name the key"
    failed=1
  elif ! cmp -s "${env_file}" ./.env || ! cmp -s "${WORK}/thehive-index.good" ./thehive/config/index.conf \
    || ! cmp -s "${WORK}/cortex-index.good" ./cortex/config/index.conf; then
    error "init.sh stops on ${label}, but .env or an index.conf changed (expected unchanged)"
    failed=1
  fi
  restore_files
  [[ "${failed}" == 0 ]] && success "init.sh stops on ${label}, and changes no file"
  return "${failed}"
}

check_unsafe_password() {
  grep -v '^elasticsearch_password=' ./.env >"${WORK}/env.unsafe"
  cat >>"${WORK}/env.unsafe" <<'_EOF_'
elasticsearch_password='keep/th\is&one'
_EOF_
  password_stops "elasticsearch_password with '/', '&' and a backslash" "${WORK}/env.unsafe" "${WORK}/init-unsafe.log"
}

check_empty_password() {
  grep -v '^elasticsearch_password=' ./.env >"${WORK}/env.empty"
  printf '%s\n' "elasticsearch_password=''" >>"${WORK}/env.empty"
  password_stops "elasticsearch_password=''" "${WORK}/env.empty" "${WORK}/init-empty.log"
}

check_missing_password() {
  grep -v '^elasticsearch_password=' ./.env >"${WORK}/env.missing"
  password_stops "no elasticsearch_password line" "${WORK}/env.missing" "${WORK}/init-missing.log"
}

check_server_name_kept() {
  local code failed=0 flow_before name flow
  save_files
  flow_before=$(env_line flow_public_url)
  set_env_line nginx_server_name 'nginx_server_name="mcp-rerun.test"'
  env -u SERVICE_HOSTNAME bash ./scripts/init.sh --yes >"${WORK}/init-name.log" 2>&1
  code=$?
  name=$(env_line nginx_server_name)
  flow=$(env_line flow_public_url)
  if [[ "${code}" != 0 ]]; then
    error "nginx_server_name=\"mcp-rerun.test\" in .env, then init.sh -> exit ${code} (expected 0)"
    failed=1
  elif [[ "${name}" != 'nginx_server_name="mcp-rerun.test"' ]]; then
    error "nginx_server_name=\"mcp-rerun.test\" in .env, then init.sh with no SERVICE_HOSTNAME -> ${name} (expected the same name)"
    failed=1
  elif [[ "${flow}" != "${flow_before}" ]]; then
    error "nginx_server_name=\"mcp-rerun.test\" in .env, then init.sh with no SERVICE_HOSTNAME -> ${flow} (expected ${flow_before})"
    failed=1
  fi
  restore_files
  [[ "${failed}" == 0 ]] && success "init.sh with no SERVICE_HOSTNAME keeps nginx_server_name and flow_public_url of .env"
  return "${failed}"
}

check_init_output_server_name() {
  grep -qF -- "https://mcp-rerun.test/mcp" "${WORK}/init-name.log" || {
    error "nginx_server_name=\"mcp-rerun.test\" in .env, then init.sh: its output does not give https://mcp-rerun.test/mcp"
    return 1
  }
  success "nginx_server_name=\"mcp-rerun.test\" in .env, then init.sh: its output gives https://mcp-rerun.test/mcp"
}

run_new_name() {
  save_files
  SERVICE_HOSTNAME=mcp-new.test bash ./scripts/init.sh --yes >"${WORK}/init-new-name.log" 2>&1
  echo "$?" >"${WORK}/new-name.code"
  env_line nginx_server_name >"${WORK}/new-name.server"
  env_line flow_public_url >"${WORK}/new-name.flow"
  cert_name >"${WORK}/new-name.cert"
  restore_files
}

check_server_name_follows() {
  local code name flow
  code=$(cat "${WORK}/new-name.code")
  name=$(cat "${WORK}/new-name.server")
  flow=$(cat "${WORK}/new-name.flow")
  if [[ "${code}" != 0 ]]; then
    error "SERVICE_HOSTNAME=mcp-new.test, then init.sh -> exit ${code} (expected 0)"; return 1
  elif [[ "${name}" != 'nginx_server_name="mcp-new.test"' ]]; then
    error "SERVICE_HOSTNAME=mcp-new.test, then init.sh -> ${name} (expected nginx_server_name=\"mcp-new.test\")"; return 1
  elif [[ "${flow}" != 'flow_public_url=https://mcp-new.test/flow' ]]; then
    error "SERVICE_HOSTNAME=mcp-new.test, then init.sh -> ${flow} (expected flow_public_url=https://mcp-new.test/flow)"; return 1
  fi
  success "init.sh with SERVICE_HOSTNAME=mcp-new.test writes the new name in nginx_server_name and flow_public_url"
}

check_certificate_kept() {
  local before after
  before=$(cat "${WORK}/cert.before")
  after=$(cert_fingerprint)
  [[ -n "${after}" && "${after}" == "${before}" ]] || {
    error "after a second init.sh, the certificate of nginx changed (expected the same SHA-256 fingerprint)"; return 1
  }
  success "after a second init.sh, the certificate of nginx is the same"
}

check_certificate_follows_name() {
  local name
  name=$(cat "${WORK}/new-name.cert")
  [[ "${name}" == "mcp-new.test" ]] || {
    error "SERVICE_HOSTNAME=mcp-new.test, then init.sh: the certificate of nginx has the name '${name}' (expected mcp-new.test)"
    return 1
  }
  success "SERVICE_HOSTNAME=mcp-new.test, then init.sh: the certificate of nginx has the name mcp-new.test"
}

check_certificate_expired_renewed() {
  local code failed=0 name
  save_files
  name=$(sed -n 's/^nginx_server_name="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' ./.env | head -n 1)
  if ! write_expired_certificate "${CERT}" "${CERT_KEY}" "${name}"; then
    error "the test cannot write an expired certificate for ${name}"
    failed=1
  elif openssl x509 -noout -checkend 0 -in "${CERT}" >/dev/null 2>&1; then
    error "the test certificate for ${name} is not expired (expected expired before init.sh)"
    failed=1
  else
    bash ./scripts/init.sh --yes >"${WORK}/init-expired.log" 2>&1
    code=$?
    if [[ "${code}" != 0 ]]; then
      error "an expired certificate for ${name}, then init.sh -> exit ${code} (expected 0)"
      failed=1
    elif ! openssl x509 -noout -checkend 0 -in "${CERT}" >/dev/null 2>&1; then
      error "an expired certificate for ${name}, then init.sh: the certificate of nginx is still expired (expected a new one)"
      failed=1
    fi
  fi
  restore_files
  [[ "${failed}" == 0 ]] && success "an expired certificate for ${name}, then init.sh: the certificate of nginx is valid"
  return "${failed}"
}

check_prompt_default() {
  local code failed=0 name
  save_files
  set_env_line nginx_server_name 'nginx_server_name="mcp-prompt.test"'
  bash ./scripts/check_permissions.sh --yes >"${WORK}/permissions-prompt.log" 2>&1
  printf '\n' | env -u SERVICE_HOSTNAME -u ASSUME_YES bash ./scripts/init.sh >"${WORK}/init-prompt.log" 2>&1
  code=$?
  name=$(env_line nginx_server_name)
  if [[ "${code}" != 0 ]]; then
    error "nginx_server_name=\"mcp-prompt.test\" in .env, then init.sh with an empty answer to the prompt -> exit ${code} (expected 0)"
    failed=1
  elif grep -q 'Initialisation did not complete' "${WORK}/init-prompt.log" \
    || ! grep -q -E 'Initialisation completed|Environment initialized successfully' "${WORK}/init-prompt.log"; then
    error "nginx_server_name=\"mcp-prompt.test\" in .env, then init.sh with an empty answer: init.sh did not initialise (another prompt took the answer)"
    failed=1
  elif [[ "${name}" != 'nginx_server_name="mcp-prompt.test"' ]]; then
    error "nginx_server_name=\"mcp-prompt.test\" in .env, then init.sh with an empty answer to the prompt -> ${name} (expected the same name)"
    failed=1
  fi
  restore_files
  [[ "${failed}" == 0 ]] && success "init.sh with an empty answer to the prompt keeps nginx_server_name of .env"
  return "${failed}"
}

check_custom_certificate() {
  local code failed=0
  if [[ -e ./certificates/server.crt || -e ./certificates/server.key || -e ./certificates/ca.pem
    || -e ./nginx/certs/ca.pem ]]; then
    error "certificates/ or nginx/certs/ already holds a custom certificate: the test does not change it"; return 1
  fi
  openssl req -x509 -nodes -days 30 -newkey rsa:2048 -keyout "${WORK}/custom.key" -out "${WORK}/custom.crt" \
    -subj "/CN=custom.test" >/dev/null 2>&1 || {
      error "the test cannot write a certificate for custom.test"; return 1
    }
  save_files
  CUSTOM_CERTS=1
  cp "${WORK}/custom.crt" ./certificates/server.crt
  cp "${WORK}/custom.key" ./certificates/server.key
  cp "${WORK}/custom.crt" ./certificates/ca.pem
  bash ./scripts/init.sh --yes >"${WORK}/init-custom.log" 2>&1
  code=$?
  if [[ "${code}" != 0 ]]; then
    error "a certificate for custom.test in certificates/, then init.sh -> exit ${code} (expected 0)"
    failed=1
  elif ! cmp -s "${WORK}/custom.crt" "${CERT}"; then
    error "a certificate for custom.test in certificates/, then init.sh: nginx/certs/server.crt is another certificate (expected the one of certificates/)"
    failed=1
  elif ! cmp -s "${WORK}/custom.crt" ./certificates/server.crt || ! cmp -s "${WORK}/custom.key" ./certificates/server.key \
    || ! cmp -s "${WORK}/custom.crt" ./certificates/ca.pem; then
    error "a certificate for custom.test in certificates/, then init.sh: a file of certificates/ changed (expected unchanged)"
    failed=1
  fi
  restore_files
  [[ "${failed}" == 0 ]] && success "a certificate for custom.test in certificates/, then init.sh: nginx gets it, and certificates/ does not change"
  return "${failed}"
}

key_sum() { shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1; }

check_flow_key_kept() {
  local after code key
  after=$(key_sum "${FLOW_KEY_FILE}")
  [[ -n "$1" && "$1" == "${after}" ]] || {
    error "${FLOW_KEY_FILE} before and after a second init.sh: SHA-256 '${1:-no file}' then '${after:-no file}' (expected the same file)"
    return 1
  }
  key=$(tr -d '\r\n' <"${FLOW_KEY_FILE}")
  printf 'Authorization: Bearer %s\n' "${key}" >"${WORK}/flow-header"
  chmod 600 "${WORK}/flow-header"
  code=$(curl_api -o /dev/null -w '%{http_code}' -H "@${WORK}/flow-header" "${THEHIVE_URL}/api/v1/user/current" 2>/dev/null) || code=""
  [[ "${code}" == "200" ]] || {
    error "after a second init.sh, GET /api/v1/user/current with the key of ${FLOW_KEY_FILE} -> HTTP ${code:-000} (expected 200)"
    return 1
  }
  success "a second init.sh keeps ${FLOW_KEY_FILE}, and TheHive accepts its key"
}

main() {
  info "=== Second init.sh run test ==="
  local failed=0 password flow_key_before
  for cmd in curl docker openssl shasum; do
    command -v "${cmd}" >/dev/null 2>&1 || {
      error "${cmd} not found"; exit 1
    }
  done
  cp -p ./.env "${WORK}/env.before"
  cert_fingerprint >"${WORK}/cert.before"
  password=$(sed -n 's/^cortex_admin_password=//p' ./.env | sed -e 's/^"//' -e 's/"$//')
  printf '{"user":"%s","password":"%s"}' "${CORTEX_ADMIN_USER}" "${password:-secret}" >"${WORK}/cortex-login.json"

  flow_key_before=$(key_sum "${FLOW_KEY_FILE}")
  check_init_succeeds || failed=1
  check_init_output || failed=1
  check_flow_key_kept "${flow_key_before}" || failed=1
  check_env_kept || failed=1
  check_certificate_kept || failed=1
  docker compose up -d --wait --wait-timeout 600 >"${WORK}/up.log" 2>&1 || {
    error "docker compose up -d --wait after a second init.sh failed"
    failed=1
  }
  docker compose restart thehive cortex >"${WORK}/restart.log" 2>&1 || {
    error "docker compose restart thehive cortex after a second init.sh failed"
    failed=1
  }
  check_thehive_login || failed=1
  check_cortex_login || failed=1
  check_unsafe_password || failed=1
  check_empty_password || failed=1
  check_missing_password || failed=1
  check_server_name_kept || failed=1
  check_init_output_server_name || failed=1
  check_prompt_default || failed=1
  run_new_name
  check_server_name_follows || failed=1
  check_certificate_follows_name || failed=1
  check_certificate_expired_renewed || failed=1
  check_custom_certificate || failed=1
  if [[ "${failed}" == 0 ]]; then
    success "=== Second init.sh run test PASSED ==="
  else
    error "=== Second init.sh run test FAILED ==="
  fi
  exit "${failed}"
}

main
