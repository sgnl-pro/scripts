#!/usr/bin/env bash
set +x
set -Eeuo pipefail
export LC_ALL=C
umask 077

# Settings for spektr-s3. Shared settings must match install-traefik.sh.
apps_dir=${APPS_DIR-/apps}
network=${DOCKER_NETWORK-traefik-proxy}
minio_host=${MINIO_HOST-signal-s3.tnsu.kz}
image=${MINIO_IMAGE-docker.io/sgnxops/minio:RELEASE.2025-04-22T22-12-26Z}
api_port=${MINIO_API_PORT-9000}
console_port=${MINIO_CONSOLE_PORT-9001}
wait_timeout=${MINIO_WAIT_TIMEOUT-90}
vault_url=${VAULT_URL-https://openbao.isweethome.ru}
vault_path=${MINIO_VAULT_PATH-tansu/data/infra/production/minio}

name=minio
app_dir=$apps_dir/$name
compose_file=$app_dir/minio-compose.yml
secret_dir=$app_dir/secrets
secret_marker=$secret_dir/.managed-by-install-minio
user_secret_file=$secret_dir/minio_root_user
password_secret_file=$secret_dir/minio_root_password
traefik_name=traefik-proxy
dynamic_dir=$apps_dir/$traefik_name/dynamic
route_name=minio-int
route_file=$dynamic_dir/$route_name.yml
marker='# Managed by spektr-s3 install-minio.sh'
project=tansu-s3-minio
stage= pending_route= pending_compose= pending_secret=

die() {
  printf 'MinIO: %s\n' "$*" >&2
  exit 1
}
cleanup() {
  if [[ -n $pending_secret ]]; then rm -f -- "$pending_secret"; fi
  if [[ -n $pending_compose ]]; then rm -f -- "$pending_compose"; fi
  if [[ -n $pending_route ]]; then rm -f -- "$pending_route"; fi
  if [[ -n $stage ]]; then rm -rf -- "$stage"; fi
}
trap cleanup EXIT
trap 'die "failed at line $LINENO"' ERR

[[ $# == 0 ]] || die 'usage: install-minio.sh (no arguments)'

[[ $apps_dir =~ ^/[a-zA-Z0-9._/-]+$ && $apps_dir != / ]] || die 'invalid APPS_DIR'
[[ $network =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ && $network != bridge ]] || die 'set a dedicated DOCKER_NETWORK'
first_label=${minio_host%%.*}
[[ $minio_host =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ && ${#minio_host} -le 245 && ${#first_label} -le 55 ]] || die 'invalid MINIO_HOST'
[[ $image =~ ^[a-z0-9][a-z0-9._/-]*:[a-zA-Z0-9_][a-zA-Z0-9_.-]*(@sha256:[a-f0-9]{64})?$ ]] || die 'MINIO_IMAGE must specify an image tag'
for port in "$api_port" "$console_port"; do
  [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && ((port <= 65535)) || die 'invalid MinIO API or console port'
done
[[ $api_port != "$console_port" ]] || die 'MinIO API and console ports must differ'
[[ $wait_timeout =~ ^[1-9][0-9]{0,4}$ ]] || die 'invalid MINIO_WAIT_TIMEOUT'
[[ $vault_url =~ ^https://[a-zA-Z0-9.:-]+$ && $vault_path =~ ^[a-zA-Z0-9_/-]+/data/[a-zA-Z0-9_/-]+$ ]] || die 'set VAULT_URL (HTTPS) and a KV v2 MINIO_VAULT_PATH'
[[ ${VAULT_TOKEN-} =~ ^[a-zA-Z0-9._-]+$ ]] || die 'set VAULT_TOKEN'
export -n VAULT_TOKEN

for dir in "$app_dir/data" "$app_dir/config" "$secret_dir" "$dynamic_dir"; do
  [[ $(realpath -m -- "$dir") == "$dir" ]] || die "use a canonical path without symlinks: $dir"
done
[[ -d $dynamic_dir ]] || die 'Traefik dynamic directory does not exist; run install-traefik.sh first'
for managed_file in "$compose_file" "$route_file"; do
  if [[ -e $managed_file || -L $managed_file ]]; then
    [[ ! -L $managed_file && -f $managed_file && $(head -n 1 -- "$managed_file") == "$marker" ]] || die "refusing to overwrite $managed_file"
  fi
done
if [[ -e $secret_dir || -L $secret_dir ]]; then
  [[ ! -L $secret_dir && -d $secret_dir && -O $secret_dir && $(stat -c %a -- "$secret_dir") == 700 ]] || die "expected a private directory owned by the installer: $secret_dir"
  [[ ! -L $secret_marker && -f $secret_marker && $(head -n 1 -- "$secret_marker") == "$marker" ]] || die "refusing to use unmanaged secret directory: $secret_dir"
  for secret_file in "$user_secret_file" "$password_secret_file"; do
    if [[ -e $secret_file || -L $secret_file ]]; then
      [[ ! -L $secret_file && -f $secret_file && -O $secret_file && $(stat -c %a -- "$secret_file") == 600 ]] || die "expected a private regular file owned by the installer: $secret_file"
    fi
  done
fi

endpoint=${DOCKER_HOST-}
if [[ -z $endpoint || -n ${DOCKER_CONTEXT-} ]]; then
  endpoint=$(docker context inspect --format '{{.Endpoints.docker.Host}}')
fi
[[ $endpoint == unix://* ]] || die 'use a local Docker Engine (Unix socket)'
compose=(docker compose --env-file /dev/null --project-directory "$app_dir" -p "$project" -f "$compose_file")
[[ $(docker network inspect -f '{{.Driver}} {{.Scope}}' "$network") == 'bridge local' ]] || die 'shared local bridge is missing; run install-traefik.sh first'
traefik_status=$(docker container inspect -f '{{index .Config.Labels "com.docker.compose.project"}} {{.State.Running}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$traefik_name") || die 'run install-traefik.sh first'
[[ $traefik_status == 'spektr-s3-traefik true healthy' || $traefik_status == 'tansu-s3-traefik true healthy' ]] || die 'Traefik deployment is not healthy; run install-traefik.sh first'
traefik_networks=$(docker container inspect -f '{{range $name, $value := .NetworkSettings.Networks}}{{println $name}}{{end}}' "$traefik_name")
grep -Fxq -- "$network" <<<"$traefik_networks" || die "Traefik is not connected to $network"
traefik_dynamic=$(docker container inspect -f '{{range .Mounts}}{{if eq .Destination "/etc/traefik/dynamic"}}{{.Source}}{{end}}{{end}}' "$traefik_name")
[[ $traefik_dynamic == "$dynamic_dir" ]] || die "Traefik does not watch $dynamic_dir"
existing=$(docker container ls -a --filter "name=^/${name}$" --format '{{.Names}} {{.Label "com.docker.compose.project"}}')
[[ -z $existing || $existing == "$name $project" ]] || die "container $name belongs to another deployment"

stage=$(mktemp -d)
vault_json=$(printf 'header = "X-Vault-Token: %s"\n' "$VAULT_TOKEN" |
  curl -q --config - --proto '=https' -fsS --max-time 30 "$vault_url/v1/$vault_path") || die 'Vault read failed'
unset VAULT_TOKEN
root_user=$(jq -er '.data.data.root_username | strings | select(length >= 3 and (test("[[:cntrl:]]") | not))' <<<"$vault_json") || die 'Vault root_username must have at least 3 characters and no control characters'
root_password=$(jq -er '.data.data.root_password | strings | select(length >= 8 and (test("[[:cntrl:]]") | not))' <<<"$vault_json") || die 'Vault root_password must have at least 8 characters and no control characters'
unset vault_json

docker image pull "$image"
mkdir -p -- "$app_dir/data" "$app_dir/config"
if [[ ! -d $secret_dir ]]; then
  mkdir -m 0700 -- "$secret_dir"
  (
    set -o noclobber
    printf '%s\n' "$marker" >"$secret_marker"
  )
fi
write_secret() {
  local target=$1 value=$2
  if ! cmp -s -- "$target" <(printf '%s' "$value"); then
    pending_secret=$(mktemp "$secret_dir/.incoming.XXXXXX")
    printf '%s' "$value" >"$pending_secret"
    mv -fT -- "$pending_secret" "$target"
    pending_secret=
  fi
}
write_secret "$user_secret_file" "$root_user"
write_secret "$password_secret_file" "$root_password"
unset root_user root_password

# File bind mounts retain their old inodes until the container is recreated.
# Use file identities, not hashes of the credentials, to trigger recreation.
secret_revision=$(stat -c '%d:%i' -- "$user_secret_file" "$password_secret_file")
secret_revision=${secret_revision//$'\n'/,}
cat >"$stage/compose.yml" <<YAML
$marker
name: $project
services:
  minio:
    image: $image
    container_name: $name
    command: [server, /data]
    restart: always
    labels:
      minio-secret-revision: "$secret_revision"
    environment:
      MINIO_ROOT_USER_FILE: /run/secrets/minio_root_user
      MINIO_ROOT_PASSWORD_FILE: /run/secrets/minio_root_password
      MINIO_ADDRESS: ":$api_port"
      MINIO_CONSOLE_ADDRESS: ":$console_port"
      MC_HOST_readiness: http://127.0.0.1:$api_port
    secrets:
      - minio_root_user
      - minio_root_password
    healthcheck:
      test: [CMD, mc, ready, readiness]
      interval: 5s
      timeout: 3s
      retries: 5
    volumes:
      - type: bind
        source: $app_dir/data
        target: /data
        bind: {create_host_path: false}
      - type: bind
        source: $app_dir/config
        target: /root/.minio
        bind: {create_host_path: false}
    logging:
      driver: json-file
      options: {max-size: '10m', max-file: '3'}
    networks: [proxy]
secrets:
  minio_root_user:
    file: ./secrets/minio_root_user
  minio_root_password:
    file: ./secrets/minio_root_password
networks:
  proxy:
    external: true
    name: $network
YAML
cat >"$stage/route.yml" <<YAML
$marker
http:
  routers:
    $route_name-api:
      rule: 'Host(\`$minio_host\`)'
      entryPoints: [websecure]
      service: $route_name-api-service
      tls: {}
    $route_name-console:
      rule: 'Host(\`console-$minio_host\`)'
      entryPoints: [websecure]
      service: $route_name-console-service
      tls: {}
  services:
    $route_name-api-service:
      loadBalancer:
        servers:
          - url: http://$name:$api_port
    $route_name-console-service:
      loadBalancer:
        servers:
          - url: http://$name:$console_port
YAML
if ! cmp -s -- "$stage/compose.yml" "$compose_file"; then
  pending_compose=$(mktemp "$app_dir/.compose.XXXXXX")
  install -m 0644 -- "$stage/compose.yml" "$pending_compose"
  mv -fT -- "$pending_compose" "$compose_file"
  pending_compose=
fi
if ! cmp -s -- "$stage/route.yml" "$route_file"; then
  pending_route=$(mktemp "$dynamic_dir/.minio.XXXXXX")
  install -m 0644 -- "$stage/route.yml" "$pending_route"
fi
"${compose[@]}" up -d --wait --wait-timeout "$wait_timeout" --pull never
if [[ -n $pending_route ]]; then
  mv -fT -- "$pending_route" "$route_file"
  pending_route=
fi
printf 'MinIO is healthy; routes configured: %s, console-%s\n' "$minio_host" "$minio_host"
