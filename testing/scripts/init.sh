#!/bin/bash

## This scripts should be run from the directory containing the file `docker-compose.yml` with the following command:
##  bash ./scripts/init.sh

SCRIPTS_DIR=$(dirname "$0")
source "${SCRIPTS_DIR}/output.sh"              # Used to display output
source "${SCRIPTS_DIR}/generate_certs.sh"      # Used to generate self signed or custom certificate
source "${SCRIPTS_DIR}/setup_flow_access.sh"   # Used to create the TheHive service account and API key of TheHive Flow
source "${SCRIPTS_DIR}/setup_cortex_access.sh" # Used to initialise Cortex and register it in TheHive

ASSUME_YES=${ASSUME_YES:-0}
for arg in "$@"; do
  case "${arg}" in
    -y | --yes) ASSUME_YES=1 ;;
    *) ;;
  esac
done

define_hostname() {
  SYSTEM_HOSTNAME=$(uname -n)
  CURRENT_HOSTNAME=$(existing_value nginx_server_name)
  local default_hostname=${CURRENT_HOSTNAME:-${SYSTEM_HOSTNAME}}
  if [[ "${ASSUME_YES}" -eq 1 ]]; then
    SERVICE_HOSTNAME="${SERVICE_HOSTNAME:-${default_hostname}}"
    return
  fi
  info "Define the server name used to connect to this server: the name of this machine when other machines connect to it, or localhost when only this workstation uses the stack"
  read -r -p "Server Name (default: ${default_hostname} ): " choice
  SERVICE_HOSTNAME=${choice:-${default_hostname}}
}

file_value() {
  local file=$1 key=$2 line
  while IFS= read -r line || [[ -n "${line}" ]]; do
    if [[ "${line}" == "${key}="* ]]; then
      line=${line#*=}
      line=${line#\"}
      printf '%s\n' "${line%\"}"
      return 0
    fi
  done <"${file}"
}

## Value of a key in the existing .env file, empty if absent
existing_value() {
  [[ -f ./.env ]] && file_value ./.env "$1"
}

## Existing secret from .env, or a new random one
secret_value() {
  local value
  value=$(existing_value "$1")
  [[ -n "${value}" ]] || value=$(openssl rand -hex 32)
  echo "${value}"
}

elasticsearch_has_data() {
  local dir=./elasticsearch/data entry
  [[ -e "${dir}" ]] || return 1
  [[ -r "${dir}" && -x "${dir}" ]] || return 0
  for entry in "${dir}"/* "${dir}"/.[!.]* "${dir}"/..?*; do
    [[ -e "${entry}" && "${entry##*/}" != .gitkeep ]] && return 0
  done
  return 1
}

elasticsearch_password() {
  local value
  value=$(existing_value elasticsearch_password)
  value=${value#\'}
  value=${value%\'}
  if [[ -z "${value}" ]]; then
    if elasticsearch_has_data; then
      error "elasticsearch_password is empty or missing in ./.env, and ./elasticsearch/data already holds data. Set elasticsearch_password to the password of this Elasticsearch, then run this script again."
      return 1
    fi
    value=$(openssl rand -hex 32)
  fi
  if [[ ! "${value}" =~ ^[A-Za-z0-9]+$ ]]; then
    error "elasticsearch_password in ./.env must hold letters and digits only."
    return 1
  fi
  echo "${value}"
}

## Value of a key in the existing .env file, or its default in dot.env.template
configured_value() {
  local value
  value=$(existing_value "$1")
  [[ -n "${value}" ]] || value=$(file_value ./dot.env.template "$1")
  echo "${value}"
}

## Writes .env from dot.env.template. Each KEY=VALUE line takes, in order: the value set by this
## script in ENV_<KEY>, the value of the existing .env, the default of the template.
render_env_file() {
  local line key var value
  (umask 077 && : >./.env.new) || {
    error "Cannot write ./.env.new"; exit 1
  }
  while IFS= read -r line || [[ -n "${line}" ]]; do
    if [[ "${line}" =~ ^([A-Za-z_][A-Za-z0-9_]*)= ]]; then
      key=${BASH_REMATCH[1]}
      var="ENV_${key}"
      if declare -p "${var}" >/dev/null 2>&1; then
        line="${key}=${!var}"
      else
        value=$(existing_value "${key}")
        [[ -n "${value}" ]] && line="${key}=${value}"
      fi
    fi
    printf '%s\n' "${line}"
  done <./dot.env.template >>./.env.new
  cat ../versions.env >>./.env.new
  mv ./.env.new ./.env
}

## TheHive Flow: render the Temporal configuration with the database password resolved
render_temporal_config() {
  local password line
  password=$(existing_value temporal_db_password)
  ## Literal substitution: no password on a command line, no sed/awk metacharacters
  while IFS= read -r line || [[ -n "${line}" ]]; do
    printf '%s\n' "${line//\$\{TEMPORAL_DB_PASSWORD\}/${password}}"
  done <./temporal/config/temporal-server.yaml.template >./temporal/config/temporal-server.yaml
  chmod 600 ./temporal/config/temporal-server.yaml
}

temporal_admin() {
  docker compose --profile admin run --rm --no-deps -T temporal-admin "$@"
}

## TheHive Flow: creates the databases and their owners, or aligns their passwords with .env.
## Passwords are read by psql from the container environment, never from a command line.
setup_databases() {
  info "Starting PostgreSQL..."
  docker compose up -d --wait postgresql || {
    error "PostgreSQL did not become healthy."; exit 1
  }

  run_database_setup || {
    error "Database setup failed."; exit 1
  }
  success "Databases ready."
}

run_database_setup() {
  docker compose exec -T postgresql psql -v ON_ERROR_STOP=1 -q -U postgres -d postgres <<'_EOSQL_'
\getenv flow_password FLOW_DB_PASSWORD
\getenv temporal_password TEMPORAL_DB_PASSWORD
SELECT 'CREATE ROLE thehive_flow LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'thehive_flow') \gexec
SELECT 'CREATE ROLE temporal LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'temporal') \gexec
SELECT format('ALTER ROLE thehive_flow PASSWORD %L', :'flow_password') \gexec
SELECT format('ALTER ROLE temporal PASSWORD %L', :'temporal_password') \gexec
SELECT 'CREATE DATABASE thehive_flow OWNER thehive_flow' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'thehive_flow') \gexec
SELECT 'CREATE DATABASE temporal OWNER temporal' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'temporal') \gexec
SELECT 'CREATE DATABASE temporal_visibility OWNER temporal' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'temporal_visibility') \gexec
-- PostgreSQL 15+ no longer grants CREATE on the public schema to every user
\connect thehive_flow
GRANT ALL ON SCHEMA public TO thehive_flow;
\connect temporal
GRANT ALL ON SCHEMA public TO temporal;
\connect temporal_visibility
GRANT ALL ON SCHEMA public TO temporal;
_EOSQL_
}

## TheHive Flow: creates the Temporal schema and namespace when missing
setup_temporal() {
  if docker compose exec -T postgresql psql -U temporal -d temporal -tAc "SELECT 1 FROM schema_version LIMIT 1" >/dev/null 2>&1; then
    info "Temporal schema already exists."
  else
    info "Creating the Temporal schema..."
    local db sql_password
    sql_password=$(existing_value temporal_db_password)
    for db in temporal visibility; do
      local dbname="temporal"
      [[ "${db}" == "visibility" ]] && dbname="temporal_visibility"
      docker compose --profile admin run --rm --no-deps -T -e SQL_PASSWORD="${sql_password}" temporal-admin \
        sh -c "temporal-sql-tool --plugin postgres12 --ep postgresql -p 5432 -u temporal --db ${dbname} setup-schema -v 0.0 \
            && temporal-sql-tool --plugin postgres12 --ep postgresql -p 5432 -u temporal --db ${dbname} update-schema -d /etc/temporal/schema/postgresql/v12/${db}/versioned" \
        || {
          error "Temporal schema creation failed for ${dbname}."; exit 1
        }
    done
    success "Temporal schema created."
  fi

  info "Starting Temporal..."
  docker compose up -d --wait temporal || {
    error "Temporal did not become healthy. Check: docker compose logs temporal"; exit 1
  }
  local deadline=$(($(date +%s) + 120)) now
  until temporal_admin temporal operator cluster health --address temporal:7233 >/dev/null 2>&1; do
    now=$(date +%s)
    [[ ${now} -gt ${deadline} ]] && {
      error "Temporal cluster is not serving. Check: docker compose logs temporal"; exit 1
    }
    sleep 3
  done

  if temporal_admin temporal operator namespace describe -n default --address temporal:7233 >/dev/null 2>&1; then
    info "Temporal namespace 'default' already exists."
  else
    temporal_admin temporal operator namespace create -n default --address temporal:7233 || {
      error "Temporal namespace creation failed."; exit 1
    }
    success "Temporal namespace 'default' created."
  fi
}

## Cortex and TheHive Flow run as the current user and reach the Docker socket through its group (docker_gid).
## Sets DOCKER_GID from a source a Cortex container run as root cannot have altered (its entrypoint gives the
## socket to 1001:1001), and gives the socket back to root:DOCKER_GID when it was altered.
setup_docker_socket() {
  local nginx_image socket_owner nginx_version os_name docker_group format="^nginx_image_version *= *'([^']*)'"
  nginx_version=$(grep -E "^nginx_image_version" ../versions.env)
  [[ "${nginx_version}" =~ ${format} ]] && nginx_version=${BASH_REMATCH[1]}
  nginx_image="nginx:${nginx_version}"
  socket_owner=$(docker run --rm --entrypoint stat -v /var/run/docker.sock:/var/run/docker.sock \
    "${nginx_image}" -c '%u:%g' /var/run/docker.sock) || {
      error "Cannot read the Docker socket owner."; exit 1
    }

  os_name=$(docker info --format '{{.OperatingSystem}}' 2>/dev/null)
  if [[ "${os_name}" == "Docker Desktop" ]]; then
    ## Owner of the socket inside the Docker Desktop VM
    DOCKER_GID=0
  else
    docker_group=$(getent group docker 2>/dev/null)
    docker_group=${docker_group#*:*:}
    DOCKER_GID=${docker_group%%:*}
  fi
  if [[ -z "${DOCKER_GID}" ]]; then
    ## No reference: the current group of the socket, unless it is the one left by Cortex
    if [[ "${socket_owner}" == "1001:1001" ]]; then
      error "The Docker socket is owned by 1001:1001 (Cortex run as root) and its original group is unknown. Restart the Docker service, then run this script again."
      exit 1
    fi
    DOCKER_GID=${socket_owner#*:}
  fi

  if [[ "${socket_owner}" != "0:${DOCKER_GID}" ]]; then
    warning "The Docker socket is owned by ${socket_owner} instead of root:${DOCKER_GID}: Cortex, TheHive Flow and the docker group of the host may not be able to use it."
    local fix_cmd=(docker run --rm --entrypoint chown -v /var/run/docker.sock:/var/run/docker.sock "${nginx_image}" "0:${DOCKER_GID}" /var/run/docker.sock)
    ## Never changes the owner of the host Docker socket without asking
    local choice="n"
    [[ "${ASSUME_YES}" -eq 1 ]] || read -r -p "Restore the Docker socket owner to root:${DOCKER_GID} ? (y/n): " choice
    if [[ "${choice}" != "y" && "${choice}" != "Y" ]]; then
      error "Initialisation stopped: restart Docker, or restore the Docker socket owner with the following command, then run this script again:
        $ ${fix_cmd[*]}"
      exit 1
    fi
    "${fix_cmd[@]}" || {
      error "Cannot restore the Docker socket owner."; exit 1
    }
    success "Docker socket owner restored."
  fi
}

# shellcheck disable=SC2034
set_env_values() {
  ENV_UID=$(id -u)
  ENV_GID=$(id -g)
  ENV_docker_gid=${DOCKER_GID}
  ENV_elasticsearch_password="'${ELASTICSEARCH_PASSWORD}'"
  ENV_nginx_server_name="\"${SERVICE_HOSTNAME}\""
  ENV_nginx_ssl_trusted_certificate="\"${NGINX_SSL_TRUSTED_CERTIFICATE_CONFIG}\""
  ENV_postgres_password=${POSTGRES_PASSWORD}
  ENV_flow_db_password=${FLOW_DB_PASSWORD}
  ENV_temporal_db_password=${TEMPORAL_DB_PASSWORD}
  ENV_s3_secret_access_key=${S3_SECRET_ACCESS_KEY}
  ENV_jwt_signing_key=${JWT_SIGNING_KEY}
  CURRENT_FLOW_URL=$(existing_value flow_public_url)
  if [[ "${SERVICE_HOSTNAME}" != "${CURRENT_HOSTNAME}" || -z "${CURRENT_FLOW_URL}" ]]; then
    ENV_flow_public_url=https://${SERVICE_HOSTNAME}/flow
  fi
}

write_flow_config() {
  (umask 077 && cat >"${THEHIVEFLOWFILE}") <<_EOF_
flow.url = "http://thehive-flow:8081"
flow.jwt_signing_key = "${JWT_SIGNING_KEY}"
features.Orchestrator.enabled = true
scalligraph.modules += org.thp.thehive.connector.flow.FlowModule
_EOF_
}

restart_running_nginx() {
  local running
  running=$(docker compose ps --quiet --status running nginx 2>/dev/null)
  if [[ -n "${running}" ]]; then
    info "Restarting nginx, so that it reads its new configuration..."
    docker compose restart nginx
  fi
}

init() {
  ELASTICSEARCH_PASSWORD=$(elasticsearch_password) || exit 1

  ## TheHive Flow secrets are kept from a previous run: its databases are initialised with them
  POSTGRES_PASSWORD=$(secret_value postgres_password)
  FLOW_DB_PASSWORD=$(secret_value flow_db_password)
  TEMPORAL_DB_PASSWORD=$(secret_value temporal_db_password)
  S3_SECRET_ACCESS_KEY=$(secret_value s3_secret_access_key)
  JWT_SIGNING_KEY=$(secret_value jwt_signing_key)
  ## Cortex superadmin password, read by setup_cortex_access and scripts/test_init_cortex.sh
  CORTEX_ADMIN_PASSWORD=$(configured_value cortex_admin_password)

  ## INIT THEHIVE CONFIGURATION
  THEHIVEINDEXFILE="./thehive/config/index.conf"
  THEHIVEINDEXFILETEMPLATE="./thehive/config/index.conf.template"
  if [[ -f "${THEHIVEINDEXFILE}" ]]; then
    rm -f "${THEHIVEINDEXFILE}"
  fi
  sed -e "s/###CHANGEME_ELASTICSEARCH_PASSWORD###/${ELASTICSEARCH_PASSWORD}/g" <"${THEHIVEINDEXFILETEMPLATE}" >"${THEHIVEINDEXFILE}"

  local play_secret
  THEHIVESECRETFILE="./thehive/config/secret.conf"
  if [[ ! -f "${THEHIVESECRETFILE}" ]]; then
    play_secret=$(openssl rand -hex 32)
    cat >"${THEHIVESECRETFILE}" <<_EOF_
play.http.secret.key="${play_secret}"
_EOF_
  else
    warning "${THEHIVESECRETFILE} file already exists and has not been modified."
  fi

  ## INIT CORTEX CONFIGURATION
  CORTEXINDEXFILE="./cortex/config/index.conf"
  CORTEXINDEXFILETEMPLATE="./cortex/config/index.conf.template"
  if [[ -f "${CORTEXINDEXFILE}" ]]; then
    rm -f "${CORTEXINDEXFILE}"
  fi
  sed -e "s/###CHANGEME_ELASTICSEARCH_PASSWORD###/${ELASTICSEARCH_PASSWORD}/g" <"${CORTEXINDEXFILETEMPLATE}" >"${CORTEXINDEXFILE}"

  CORTEXSECRETFILE="./cortex/config/secret.conf"
  if [[ ! -f "${CORTEXSECRETFILE}" ]]; then
    play_secret=$(openssl rand -hex 32)
    cat >"${CORTEXSECRETFILE}" <<_EOF_
play.http.secret.key="${play_secret}"
_EOF_
  else
    warning "${CORTEXSECRETFILE} file already exists and has not been modified."
  fi

  setup_docker_socket

  ## CREATE .env FILE
  ENVFILE="./.env"
  # Ask user for service hostname
  define_hostname
  check_user_certificates "${SERVICE_HOSTNAME}"
  # bash $(dirname $0)/generate_certs.sh ${SYSTEM_HOSTNAME} # Generate Nginx self-signed certificates if no certificate is installed.
  ## Values set by this script, the others come from the existing .env or dot.env.template
  set_env_values
  render_env_file

  ## INIT THEHIVE FLOW
  render_temporal_config
  ## TheHive connection to TheHive Flow, included by thehive/config/application.conf
  THEHIVEFLOWFILE="./thehive/config/flow.conf"
  if [[ ${#JWT_SIGNING_KEY} -lt 32 || "${JWT_SIGNING_KEY}" == *[\"\\]* ]]; then
    error "Invalid jwt_signing_key in ${ENVFILE}: at least 32 characters, without quotes or backslashes (is openssl installed?)"
    exit 1
  fi
  ## Created readable by its owner only: the file holds the JWT signing key
  write_flow_config || {
    error "Cannot write ${THEHIVEFLOWFILE}"; exit 1
  }
  chmod 600 "${THEHIVEFLOWFILE}" || {
    error "Cannot set permissions on ${THEHIVEFLOWFILE}"; exit 1
  }
  ## TheHive Flow does not start without a TheHive API key file: placeholder until setup_thehive_flow_access replaces it
  THEHIVE_API_KEY_FILE="./thehive-flow/secret/thehive-api-key"
  if [[ ! -s "${THEHIVE_API_KEY_FILE}" ]]; then
    printf '%s' "${FLOW_API_KEY_PLACEHOLDER}" >"${THEHIVE_API_KEY_FILE}"
    chmod 600 "${THEHIVE_API_KEY_FILE}"
  fi
  setup_databases
  setup_temporal
  setup_thehive_flow_access
  setup_mcp_client_access
  setup_cortex_access
  restart_running_nginx

  info "Addresses and default accounts:
        TheHive:            https://${SERVICE_HOSTNAME}/thehive
        Cortex:             https://${SERVICE_HOSTNAME}/cortex
        TheHive MCP server: https://${SERVICE_HOSTNAME}/mcp, with the header X-TheHive-Api-Key: <TheHive API key>
        TheHive superadmin: ${THEHIVE_ADMIN_USER} / ${THEHIVE_ADMIN_PASSWORD}
        TheHive analyst:    ${UI_USER} / ${UI_PASSWORD}
        MCP client account: ${MCP_CLIENT_USER}, its API key in ${MCP_CLIENT_KEY_FILE}
        Cortex superadmin:  ${CORTEX_ADMIN_USER} / ${CORTEX_ADMIN_PASSWORD} (cortex_admin_password in .env)
        Change these passwords before exposing this host.
        "
}

check_permissions() {
  if [[ "${ASSUME_YES}" -eq 1 ]]; then
    bash "${SCRIPTS_DIR}/check_permissions.sh" --yes
  else
    bash "${SCRIPTS_DIR}/check_permissions.sh"
  fi
}

## ENSURE PERMISSIONS ARE WELL SET BEFORE INITIALISING
if check_permissions; then
  init
  success "Environment initialized successfully. Run 'docker compose up -d --wait' to start the application stack."
else
  error "Initialisation did not complete due to permissions issue. Please run ./scripts/check_permissions.sh to check"
fi
