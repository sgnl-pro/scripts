#!/usr/bin/env bash
set +x # Пароль не должен попадать в трассировку даже при bash -x.
set +a # Не экспортируем переменные скрипта даже при bash -a.
set -euo pipefail

# Значения по умолчанию для PostgreSQL 18. Профиль из роли: Linux, web, 2 CPU,
# 12 GB RAM, 300 соединений, SSD. Перед установкой проверьте ресурсы хоста.
stack_dir=/apps/postgres
compose_filename=docker-compose.yml
image=sgnxops/postgres:18.6@sha256:a8d82d2d6f0aeeb375a29c1c0c0062623ca383220cfd99905d0a597145a8601f
publish_address=0.0.0.0
client_cidr=10.0.0.0/23
docker_socket=/var/run/docker.sock
vault_url=${VAULT_URL-}
vault_path=${POSTGRES_VAULT_PATH-}
readonly project=tansu container_name=postgres
readonly -a tuning=(
  listen_addresses='*'
  max_connections=300
  shared_buffers=3GB
  effective_cache_size=9GB
  maintenance_work_mem=768MB
  checkpoint_completion_target=0.9
  wal_buffers=16MB
  default_statistics_target=100
  random_page_cost=1.1
  effective_io_concurrency=200
  work_mem=10213kB
  huge_pages=off
  min_wal_size=1GB
  max_wal_size=4GB
)

die() {
  printf 'Ошибка: %s\n' "$*" >&2
  exit 1
}
usage() {
  printf '%s\n' \
    "Использование: ${0##*/} [параметры]" \
    '  --stack-dir DIR       каталог стека (по умолчанию /apps/postgres)' \
    '  --image IMAGE         образ PostgreSQL 18 (по умолчанию postgres:18.6-trixie)' \
    '  --publish-address IP  IPv4 для публикации порта 5432 (по умолчанию 0.0.0.0)' \
    '  --client-cidr CIDR    сеть доступа для sgnl и monitoring (по умолчанию 10.0.0.0/23)' \
    '  --docker-socket PATH  локальный Unix-сокет Docker (по умолчанию /var/run/docker.sock)' \
    'OpenBao: задайте VAULT_URL (HTTPS), POSTGRES_VAULT_PATH (mount/data/path) и VAULT_TOKEN.' \
    'Секрет KV v2 должен содержать sgnl_password и monitoring_password.' \
    'Запускает новый стек; уже существующие файлы и данные не заменяет.'
}

while (($#)); do
  case $1 in
  -h | --help)
    usage
    exit 0
    ;;
  --stack-dir | --image | --publish-address | --client-cidr | --docker-socket)
    [[ $# -ge 2 && -n $2 && $2 != --* ]] || die "Нет значения для $1."
    case $1 in
    --stack-dir) stack_dir=$2 ;;
    --image) image=$2 ;;
    --publish-address) publish_address=$2 ;;
    --client-cidr) client_cidr=$2 ;;
    --docker-socket) docker_socket=$2 ;;
    esac
    shift 2
    ;;
  *) die "Неизвестный параметр: $1. См. --help." ;;
  esac
done

[[ $vault_url =~ ^https://[a-zA-Z0-9][a-zA-Z0-9.-]*(:[0-9]{1,5})?$ ]] || die 'Задайте VAULT_URL: HTTPS-адрес OpenBao без пути.'
[[ $vault_path =~ ^([a-zA-Z0-9_-]+/)+data/[a-zA-Z0-9_-]+(/[a-zA-Z0-9_-]+)*$ ]] ||
  die 'Задайте POSTGRES_VAULT_PATH: путь KV v2 в формате mount/data/path, без /v1/.'
[[ ${VAULT_TOKEN-} =~ ^[a-zA-Z0-9._-]+$ ]] || die 'Задайте VAULT_TOKEN для чтения секрета OpenBao.'
# curl получит заголовок через stdin, не через аргументы или окружение.
export -n VAULT_TOKEN

is_ipv4() {
  local a b c d octet
  [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -r a b c d <<<"$1"
  for octet in "$a" "$b" "$c" "$d"; do
    [[ $octet == 0 || $octet != 0* ]] && ((10#$octet <= 255)) || return 1
  done
}

[[ $stack_dir =~ ^(/[a-zA-Z0-9_.-]+)+$ ]] && [[ $(realpath -m -- "$stack_dir") == "$stack_dir" ]] ||
  die 'Нужен абсолютный путь к каталогу без пробелов, симлинков и компонентов «.» или «..».'
[[ $compose_filename =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*[.]ya?ml$ ]] ||
  die 'Укажите имя Compose-файла с расширением .yml или .yaml, без пути.'
compose_file="$stack_dir/$compose_filename"
[[ $image =~ ^[a-zA-Z0-9][a-zA-Z0-9._:/-]*(:[a-zA-Z0-9_][a-zA-Z0-9_.-]*|@sha256:[a-f0-9]{64})$ ]] ||
  die 'Укажите образ с тегом или digest, без пробелов.'
is_ipv4 "$publish_address" || die 'Адрес публикации должен быть IPv4 без маски (например, 0.0.0.0).'
[[ $client_cidr =~ ^[^/]+/(0|[1-9]|[12][0-9]|3[0-2])$ ]] && is_ipv4 "${client_cidr%/*}" ||
  die 'Сеть клиентов должна быть IPv4 CIDR (например, 10.0.0.0/23).'
IFS=. read -r a b c d <<<"${client_cidr%/*}"
network=$(((a << 24) | (b << 16) | (c << 8) | d))
(((network & ((1 << (32 - ${client_cidr#*/})) - 1)) == 0)) ||
  die 'В CIDR нужен адрес сети без битов хоста (10.0.0.0/23, не 10.0.0.120/23).'
[[ $docker_socket == /* && -S $docker_socket ]] || die 'Укажите путь к локальному Unix-сокету Docker.'
for setting in "${tuning[@]}"; do
  [[ $setting =~ ^[a-z_][a-z0-9_]*=([0-9]+(\.[0-9]+)?[a-zA-Z]*|off|on|\*)$ ]] ||
    die "Недопустимый формат параметра PostgreSQL: ${setting%%=*}."
done

for executable in curl jq docker; do
  command -v "$executable" >/dev/null || die "Не найдена команда $executable."
done

# Не наследуем экспортированные переменные, в которые попадут секреты.
unset vault_json sgnl_password monitoring_password
vault_json=$(printf 'header = "X-Vault-Token: %s"\n' "$VAULT_TOKEN" |
  curl -q --config - --proto '=https' -fsS --max-time 30 "$vault_url/v1/$vault_path") ||
  die 'Не удалось прочитать секрет OpenBao.'
unset VAULT_TOKEN

read_vault_password() {
  local field=$1
  jq -er --arg field "$field" \
    '.data.data[$field] | strings | select(test("[^[:space:]]") and (test("[[:cntrl:]]") | not))' \
    <<<"$vault_json" 2>/dev/null ||
    die "Секрет KV v2 должен содержать непустое строковое поле $field без управляющих символов."
}
sgnl_password=$(read_vault_password sgnl_password)
monitoring_password=$(read_vault_password monitoring_password)
unset vault_json
docker_local=(docker --host "unix://$docker_socket")
compose=("${docker_local[@]}" compose --env-file /dev/null --project-directory "$stack_dir" --project-name "$project" -f "$compose_file")
"${docker_local[@]}" compose version >/dev/null

if [[ -e $stack_dir && ! -d $stack_dir ]]; then
  die "Путь не является каталогом: $stack_dir."
fi
mkdir -p -- "$stack_dir" || die "Нет доступа на запись в $stack_dir."
exec {lock_fd}<"$stack_dir"
flock -n "$lock_fd" || die "Другой экземпляр уже работает с $stack_dir."
shopt -s nullglob dotglob
entries=("$stack_dir"/*)
((${#entries[@]} == 0)) || die "Каталог $stack_dir не пуст; установка поверх существующих файлов запрещена."
existing=$("${docker_local[@]}" container ls -aq --filter "label=com.docker.compose.project=$project")
[[ -z $existing ]] || die "На этом Docker уже есть контейнеры проекта $project."
existing=$("${docker_local[@]}" container ls -aq --filter "name=^/${container_name}$")
[[ -z $existing ]] || die "Имя контейнера $container_name уже занято на этом Docker."

# 0755 на корне bind mount позволяет postgres пройти к PGDATA; initdb/entrypoint
# выставят права 0700 на самом кластере и назначат его владельца внутри контейнера.
umask 022
mkdir -m 0755 -- "$stack_dir/config" "$stack_dir/data"
set -o noclobber
# Кастомный образ должен использовать штатный entrypoint PostgreSQL или совместимый с ним.
cat >"$compose_file" <<YAML
services:
  postgres:
    container_name: $container_name
    image: '$image'
    restart: unless-stopped
    init: true
    stop_grace_period: 120s
    shm_size: 1g
    security_opt:
      - no-new-privileges:true
    command:
      - postgres
      - -c
      - config_file=/etc/postgresql/postgresql.conf
    environment:
      PGDATA: /var/lib/postgresql/18/docker
      POSTGRES_USER: postgres
      POSTGRES_INITDB_ARGS: --locale=C.utf8 --encoding=UTF8 --auth-local=peer --auth-host=trust
      # trust applies only to the generated HBA in PGDATA; the server uses /etc/postgresql/pg_hba.conf.
      POSTGRES_HOST_AUTH_METHOD: trust
    ports:
      - "$publish_address:5432:5432"
    volumes:
      - type: bind
        source: ./data
        target: /var/lib/postgresql
        bind:
          create_host_path: false
      - type: bind
        source: ./config
        target: /etc/postgresql
        read_only: true
        bind:
          create_host_path: false
    ulimits:
      nofile: 65535
      nproc: 65535
    healthcheck:
      # TCP отличает основной сервер от временного initdb-сервера на сокете.
      test: ["CMD", "pg_isready", "-h", "127.0.0.1", "-p", "5432"]
      interval: 5s
      timeout: 5s
      retries: 12
      start_period: 30s
YAML

{
  printf "%s\n" "hba_file = '/etc/postgresql/pg_hba.conf'" 'port = 5432' \
    "unix_socket_directories = '/var/run/postgresql'" "password_encryption = 'scram-sha-256'"
  for setting in "${tuning[@]}"; do
    printf "%s = '%s'\n" "${setting%%=*}" "${setting#*=}"
  done
} >"$stack_dir/config/postgresql.conf"

printf '%s\n' 'local all postgres peer' 'local all all reject' 'host all postgres all reject' \
  "host all sgnl $client_cidr scram-sha-256" \
  "host all monitoring $client_cidr scram-sha-256" >"$stack_dir/config/pg_hba.conf"

trap 'printf "Установка завершилась ошибкой. Файлы или контейнер могли остаться в %s. Проверьте состояние; скрипт ничего не удаляет автоматически.\n" "$stack_dir" >&2' ERR
"${compose[@]}" config -q
"${compose[@]}" up -d --wait --wait-timeout 180 --no-recreate

psql=("${compose[@]}" exec -T --user postgres -e LC_ALL=C postgres psql -X -w -U postgres -d postgres -v ON_ERROR_STOP=1)
"${psql[@]}" -q <<'SQL'
BEGIN;
CREATE ROLE sgnl LOGIN CREATEDB;
CREATE ROLE monitoring LOGIN;
GRANT pg_monitor, pg_read_all_settings, pg_read_all_stats TO monitoring;
COMMIT;
CREATE DATABASE sgnl OWNER sgnl ENCODING 'UTF8' LC_COLLATE 'C.utf8' LC_CTYPE 'C.utf8' TEMPLATE template0;
SQL

# \password читает stdin без TTY и передаёт серверу SCRAM-верификатор,
# а не открытый пароль в SQL. Убираем только подсказки; pipefail сохраняет ошибки psql.
set_role_password() {
  local role=$1 line
  printf '%s\n' "$2" "$2" | "${psql[@]}" -q -c "\\password $role" 2>&1 |
    while IFS= read -r line || [[ -n $line ]]; do
      case $line in
      "Enter new password for user \"$role\":"* | "Enter it again:"*) ;;
      *) printf '%s\n' "$line" >&2 ;;
      esac
    done
}
set_role_password sgnl "$sgnl_password"
set_role_password monitoring "$monitoring_password"
unset sgnl_password monitoring_password
verified=$("${psql[@]}" -Atq -c "SELECT count(*) FROM pg_authid WHERE rolname IN ('sgnl', 'monitoring') AND rolcanlogin AND rolpassword LIKE 'SCRAM-SHA-256\$%'")
[[ $verified == 2 ]] || die 'Для sgnl или monitoring не настроен вход с SCRAM; проверьте установку вручную.'

printf 'PostgreSQL готов: %s:5432; БД и пользователь sgnl; Compose: %s\n' "$publish_address" "$compose_file"
