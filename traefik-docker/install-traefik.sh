#!/usr/bin/env bash
set +x
set -Eeuo pipefail
export LC_ALL=C
umask 077

# Settings for spektr-s3. Shared settings must match install-minio.sh.
apps_dir=${APPS_DIR-/apps}
network=${DOCKER_NETWORK-traefik-proxy}
minio_host=${MINIO_HOST-signal-s3.tnsu.kz}
image=${TRAEFIK_IMAGE-docker.io/traefik:v3.6}
http_port=${TRAEFIK_HTTP_PORT-80}
https_port=${TRAEFIK_HTTPS_PORT-443}
wait_timeout=${TRAEFIK_WAIT_TIMEOUT-60}
vault_url=${VAULT_URL-https://openbao.isweethome.ru}
vault_path=${TRAEFIK_VAULT_PATH-tansu/data/infra/production/certificates}
vault_cert_field=${TRAEFIK_VAULT_CERT_FIELD-s3_crt}
vault_key_field=${TRAEFIK_VAULT_KEY_FIELD-s3_key}

name=traefik-proxy
app_dir=$apps_dir/$name
compose_file=$app_dir/traefik-compose.yml
static_file=$app_dir/static.yml
env_file=$app_dir/.sec.env
dynamic_dir=$app_dir/dynamic
cert_dir=$app_dir/data/certs
letsencrypt_dir=$app_dir/data/letsencrypt
cert_filename=tls.crt
key_filename=tls.key
route_file=$dynamic_dir/common.yml
legacy_route_file=$dynamic_dir/tansu-s3-tls.yml
legacy_route_backup=$legacy_route_file.bak
marker='# Managed by tansu-s3 install-traefik.sh'
project=tansu-s3-traefik
stage= pending_route= pending_cert= pending_config=

die() {
  printf 'Traefik: %s\n' "$*" >&2
  exit 1
}
cleanup() {
  if [[ -n $pending_config ]]; then rm -f -- "$pending_config"; fi
  if [[ -n $pending_route ]]; then rm -f -- "$pending_route"; fi
  if [[ -n $pending_cert ]]; then rm -rf -- "$pending_cert"; fi
  if [[ -n $stage ]]; then rm -rf -- "$stage"; fi
}
trap cleanup EXIT
trap 'die "failed at line $LINENO"' ERR

[[ $# == 0 ]] || die 'usage: install-traefik.sh (no arguments)'

[[ $apps_dir =~ ^/[a-zA-Z0-9._/-]+$ && $apps_dir != / ]] || die 'invalid APPS_DIR'
[[ $network =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ && $network != bridge ]] || die 'set a dedicated DOCKER_NETWORK'
first_label=${minio_host%%.*}
[[ $minio_host =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ && ${#minio_host} -le 245 && ${#first_label} -le 55 ]] || die 'invalid MINIO_HOST'
[[ $image =~ ^[a-z0-9][a-z0-9._/-]*:[a-zA-Z0-9_][a-zA-Z0-9_.-]*(@sha256:[a-f0-9]{64})?$ ]] || die 'TRAEFIK_IMAGE must specify an image tag'
for port in "$http_port" "$https_port"; do
  [[ $port =~ ^[1-9][0-9]{0,4}$ ]] && ((port <= 65535)) || die 'invalid HTTP or HTTPS port'
done
[[ $http_port != "$https_port" ]] || die 'HTTP and HTTPS ports must differ'
[[ $wait_timeout =~ ^[1-9][0-9]{0,4}$ ]] || die 'invalid TRAEFIK_WAIT_TIMEOUT'
[[ $vault_url =~ ^https://[a-zA-Z0-9.:-]+$ && $vault_path =~ ^[a-zA-Z0-9_/-]+/data/[a-zA-Z0-9_/-]+$ ]] || die 'set VAULT_URL (HTTPS) and a KV v2 TRAEFIK_VAULT_PATH'
[[ -n $vault_cert_field && -n $vault_key_field && $vault_cert_field != "$vault_key_field" ]] || die 'TRAEFIK_VAULT_CERT_FIELD and TRAEFIK_VAULT_KEY_FIELD must be non-empty and different'
[[ ${VAULT_TOKEN-} =~ ^[a-zA-Z0-9._-]+$ ]] || die 'set VAULT_TOKEN'
export -n VAULT_TOKEN

for dir in "$dynamic_dir" "$cert_dir" "$letsencrypt_dir"; do
  [[ $(realpath -m -- "$dir") == "$dir" ]] || die "use a canonical path without symlinks: $dir"
done
for managed_file in "$compose_file" "$static_file" "$route_file" "$legacy_route_file"; do
  if [[ -e $managed_file || -L $managed_file ]]; then
    [[ ! -L $managed_file && -f $managed_file && $(head -n 1 -- "$managed_file") == "$marker" ]] || die "refusing to overwrite $managed_file"
  fi
done
if [[ -f $legacy_route_file ]]; then
  [[ ! -e $legacy_route_backup && ! -L $legacy_route_backup ]] || die "backup already exists: $legacy_route_backup"
fi
if [[ -e $env_file || -L $env_file ]]; then
  [[ ! -L $env_file && -f $env_file && -r $env_file ]] || die "expected a readable regular file: $env_file"
fi

endpoint=${DOCKER_HOST-}
if [[ -z $endpoint || -n ${DOCKER_CONTEXT-} ]]; then
  endpoint=$(docker context inspect --format '{{.Endpoints.docker.Host}}')
fi
[[ $endpoint == unix:///* ]] || die 'use a local Docker Engine (Unix socket)'
docker_socket=${endpoint#unix://}
[[ $docker_socket =~ ^/[a-zA-Z0-9._/-]+$ && -S $docker_socket ]] || die 'Docker socket is not a local Unix socket file'
compose=(docker compose --env-file /dev/null --project-directory "$app_dir" -p "$project" -f "$compose_file")
networks=$(docker network ls --format '{{.Name}}')
network_exists=false
if grep -Fxq -- "$network" <<<"$networks"; then
  [[ $(docker network inspect -f '{{.Driver}} {{.Scope}}' "$network") == 'bridge local' ]] || die 'existing network is not a local bridge'
  network_exists=true
fi
existing=$(docker container ls -a --filter "name=^/${name}$" --format '{{.Names}} {{.Label "com.docker.compose.project"}} {{.Label "com.docker.compose.service"}}')
if [[ $existing == "$name $project traefik" ]]; then
  die "existing container $name uses the old Compose service 'traefik'; migrate it before switching to '$name'"
fi
[[ -z $existing || $existing == "$name $project $name" ]] || die "container $name belongs to another deployment"

stage=$(mktemp -d)
vault_json=$(printf 'header = "X-Vault-Token: %s"\n' "$VAULT_TOKEN" |
  curl -q --config - --proto '=https' -fsS --max-time 30 "$vault_url/v1/$vault_path") || die 'Vault read failed'
unset VAULT_TOKEN
jq -er --arg field "$vault_cert_field" '.data.data[$field] | strings | select(length > 0)' <<<"$vault_json" >"$stage/$cert_filename" || die 'missing or invalid certificate field in Vault (TRAEFIK_VAULT_CERT_FIELD)'
jq -er --arg field "$vault_key_field" '.data.data[$field] | strings | select(length > 0)' <<<"$vault_json" >"$stage/$key_filename" || die 'missing or invalid private key field in Vault (TRAEFIK_VAULT_KEY_FIELD)'
unset vault_json
cert_public=$(openssl x509 -in "$stage/$cert_filename" -pubkey -noout) || die 'invalid TLS certificate'
key_public=$(openssl pkey -in "$stage/$key_filename" -passin pass: -pubout) || die 'invalid or encrypted TLS key'
[[ $cert_public == "$key_public" ]] || die 'TLS certificate and key do not match'
for host in "$minio_host" "console-$minio_host"; do
  openssl verify -partial_chain -trusted "$stage/$cert_filename" -verify_hostname "$host" "$stage/$cert_filename" >/dev/null || die "TLS certificate is not valid for $host"
done
cert_version=$(sha256sum <"$stage/$cert_filename")
# Keep old directories (bare SHA-256, with wildcard filenames) untouched.
cert_version=tls-${cert_version%% *}
if [[ -e $cert_dir/$cert_version || -L $cert_dir/$cert_version ]]; then
  [[ ! -L $cert_dir/$cert_version && ! -L $cert_dir/$cert_version/$cert_filename && ! -L $cert_dir/$cert_version/$key_filename ]] &&
    cmp -s -- "$stage/$cert_filename" "$cert_dir/$cert_version/$cert_filename" &&
    cmp -s -- "$stage/$key_filename" "$cert_dir/$cert_version/$key_filename" || die 'existing TLS version differs from Vault files'
fi

cat >"$stage/tls.yml" <<YAML
$marker
tls:
  certificates:
    - certFile: /certs/$cert_version/$cert_filename
      keyFile: /certs/$cert_version/$key_filename
  stores:
    default:
      defaultCertificate:
        certFile: /certs/$cert_version/$cert_filename
        keyFile: /certs/$cert_version/$key_filename
YAML
redirect_to=websecure
if [[ $https_port != 443 ]]; then redirect_to=":$https_port"; fi
cat >"$stage/static.yml" <<YAML
$marker
global:
  checkNewVersion: false
  sendAnonymousUsage: false
api:
  dashboard: true
  debug: false
  insecure: true
entryPoints:
  traefik:
    address: ":8080"
  web:
    address: ":80"
    http:
      redirections:
        entryPoint:
          permanent: true
          scheme: https
          to: "$redirect_to"
  websecure:
    address: ":443"
    transport:
      respondingTimeouts:
        writeTimeout: 1800s
providers:
  docker:
    endpoint: unix:///var/run/docker.sock
    exposedByDefault: false
    network: "$network"
  file:
    directory: /etc/traefik/dynamic
    watch: true
log:
  level: INFO
ping: {}
accessLog: {}
metrics:
  prometheus:
    addEntrypointsLabels: true
    addRoutersLabels: true
    addServicesLabels: true
    buckets:
      - 0.1
      - 0.3
      - 1.2
      - 5.0
YAML
static_hash=$(sha256sum <"$stage/static.yml")
static_hash=${static_hash%% *}
cat >"$stage/compose.yml" <<YAML
$marker
name: $project
services:
  $name:
    env_file: .sec.env
    image: $image
    container_name: $name
    restart: unless-stopped
    labels:
      # Recreate the container when the bind-mounted static configuration changes.
      traefik-static-sha256: "$static_hash"
    healthcheck:
      test: [CMD, traefik, healthcheck, --configFile=/etc/traefik/traefik.yml]
      interval: 5s
      timeout: 3s
      retries: 5
    ports:
      - "$http_port:80"
      - "$https_port:443"
    volumes:
      - type: bind
        source: $docker_socket
        target: /var/run/docker.sock
        read_only: true
        bind:
          create_host_path: false
      - $letsencrypt_dir:/letsencrypt
      - ./static.yml:/etc/traefik/traefik.yml:ro
      - ./dynamic:/etc/traefik/dynamic:ro
      - $cert_dir:/certs:ro
    logging:
      driver: json-file
      options:
        max-size: '10m'
        max-file: '3'
    networks:
      - "$network"
networks:
  "$network":
    external: true
YAML

docker image pull "$image"
mkdir -p -- "$dynamic_dir" "$cert_dir" "$letsencrypt_dir"
if [[ ! -f $env_file ]]; then
  (
    set -o noclobber
    : >"$env_file"
  )
fi
if [[ ! -d $cert_dir/$cert_version ]]; then
  pending_cert=$(mktemp -d "$cert_dir/.tls.XXXXXX")
  install -m 0644 -- "$stage/$cert_filename" "$pending_cert/$cert_filename"
  install -m 0600 -- "$stage/$key_filename" "$pending_cert/$key_filename"
  mv -T -- "$pending_cert" "$cert_dir/$cert_version"
  pending_cert=
fi
if ! cmp -s -- "$stage/tls.yml" "$route_file"; then
  pending_route=$(mktemp "$dynamic_dir/.tls.XXXXXX")
  install -m 0644 -- "$stage/tls.yml" "$pending_route"
  mv -fT -- "$pending_route" "$route_file"
  pending_route=
fi
if [[ -f $legacy_route_file ]]; then
  mv -T -- "$legacy_route_file" "$legacy_route_backup"
fi
publish_config() {
  local source=$1 target=$2
  if ! cmp -s -- "$source" "$target"; then
    pending_config=$(mktemp "$app_dir/.config.XXXXXX")
    install -m 0644 -- "$source" "$pending_config"
    mv -fT -- "$pending_config" "$target"
    pending_config=
  fi
}
publish_config "$stage/static.yml" "$static_file"
publish_config "$stage/compose.yml" "$compose_file"
if ! $network_exists; then docker network create --driver bridge "$network" >/dev/null; fi
"${compose[@]}" up -d --wait --wait-timeout "$wait_timeout" --pull never
printf 'Traefik is healthy on %s. Run install-minio.sh next.\n' "$network"
