#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  printf '%s\n' 'Usage: sudo ./install-docker.sh' \
    'Installs Docker CE and Compose on Ubuntu amd64, using the official stable APT repository.' \
    'Removes conflicting packages (including containerd/runc), manages daemon.json, and adds $sgnlUser to the docker group.' \
    'Package replacement or a daemon restart may interrupt running containers; docker group membership grants root-equivalent access.'
}

sgnlUser="signal-guest"

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}
case ${1:-} in -h | --help)
  usage
  exit 0
  ;;
esac
(($# == 0)) || die 'See --help'
((EUID == 0)) || die 'Run as root'
[[ -d /run/systemd/system ]] || die 'systemd is required'
source /etc/os-release
[[ $ID == ubuntu && $(dpkg --print-architecture) == amd64 ]] || die 'Only Ubuntu amd64 is supported'
[[ ${VERSION_CODENAME:-} =~ ^[a-z][a-z0-9]+$ ]] || die 'Ubuntu codename is missing or invalid'

umask 077
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export DEBIAN_FRONTEND=noninteractive

apt-get update
apt-get install -y --no-upgrade curl wget ca-certificates gnupg
install -d -m 0755 /etc/apt/keyrings
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --retry 3 \
  https://download.docker.com/linux/ubuntu/gpg -o "$tmp/docker.asc"
install -m 0644 "$tmp/docker.asc" /etc/apt/keyrings/docker.asc
printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu %s stable\n' \
  "$VERSION_CODENAME" >"$tmp/docker.list"
install -m 0644 "$tmp/docker.list" /etc/apt/sources.list.d/docker.list
apt-get update

obsolete=()
for pkg in docker.io docker-doc docker-compose docker-compose-v2 containerd runc; do
  status=$(dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null) || continue
  [[ $status == installed ]] && obsolete+=("$pkg")
done
if ((${#obsolete[@]})); then
  apt-get remove -y "${obsolete[@]}"
fi
apt-get install -y --no-upgrade docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

install -d -m 0755 /etc/docker
conf=/etc/docker/daemon.json
cat >"$tmp/daemon.json" <<'JSON'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "100m",
    "max-file": "5"
  }
}
JSON
dockerd --validate --config-file="$tmp/daemon.json"
changed=false
if ! cmp -s "$tmp/daemon.json" "$conf"; then
  if [[ -e $conf ]]; then
    backup=$(mktemp "$conf.bak.XXXXXXXX")
    install -m 0600 "$conf" "$backup"
    printf 'Previous Docker configuration saved to %s\n' "$backup"
  fi
  install -m 0644 "$tmp/daemon.json" "$conf"
  changed=true
fi
chown root:root "$conf"
chmod 0644 "$conf"
systemctl daemon-reload
systemctl enable docker.service
if $changed && systemctl is-active --quiet docker.service; then
  systemctl restart docker.service
else
  systemctl start docker.service
fi
usermod -aG docker $sgnlUser
printf 'Docker is running. %s must log in again to activate docker group membership.\n' "$sgnlUser"
