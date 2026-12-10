#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C

usage() {
  cat <<'EOF'
Usage: install.sh --node-ip IPV4 [options]
  --check-only               Download and validate files; no installation
  --user NAME                Owner of the admin kubeconfig (default: sudo caller or current user)
  --group NAME               Group of the admin kubeconfig (default: owner's primary group)
  --api-address IPV4         API address (default: --node-ip)
  --api-san NAME_OR_IP       Additional API certificate SAN; repeatable
  --node-name NAME           Node name to wait for (default: lowercase hostname)
  --pod-cidr IPV4/PREFIX     Pod network (default: 172.16.0.0/16)
  --service-cidr IPV4/PREFIX Service network (default: 172.17.0.0/16)
  -h, --help                 Show usage
Run checker_k0s_preflight.sh first. See README.md for version/timeout overrides.
EOF
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}
log() { printf '==> %s\n' "$*"; }
exists() { [[ -e $1 || -L $1 ]]; }

node_ip= api_address= node_name= check_only=false
admin_user= admin_group=
pod_cidr=172.16.0.0/16 service_cidr=172.17.0.0/16
sans=()
while (($#)); do
  case $1 in
  -h | --help)
    usage
    exit 0
    ;;
  --check-only)
    check_only=true
    shift
    continue
    ;;
  --user | --group | --node-ip | --api-address | --api-san | --node-name | --pod-cidr | --service-cidr)
    [[ -n ${2:-} && $2 != --* ]] || die "Missing value for $1"
    case $1 in
    --user) admin_user=$2 ;;
    --group) admin_group=$2 ;;
    --node-ip) node_ip=$2 ;;
    --api-address) api_address=$2 ;;
    --api-san) sans+=("$2") ;;
    --node-name) node_name=$2 ;;
    --pod-cidr) pod_cidr=$2 ;;
    --service-cidr) service_cidr=$2 ;;
    esac
    shift 2
    ;;
  *) die "Unknown option: $1 (see --help)" ;;
  esac
done

# shellcheck source=resources.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/resources.sh"
validate_resources
ready_retries=${K0S_READY_RETRIES:-180}
ready_delay=${K0S_READY_DELAY:-5}
inotify_instances=${K0S_INOTIFY_MAX_USER_INSTANCES:-1024}
inotify_watches=${K0S_INOTIFY_MAX_USER_WATCHES:-1048576}
chart_timeout=${K0S_CHART_TIMEOUT:-15m}

ipv4() {
  local a b c d octet
  [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -r a b c d <<<"$1"
  for octet in "$a" "$b" "$c" "$d"; do
    [[ $octet == 0 || $octet != 0* ]] && ((10#$octet <= 255)) || return 1
  done
}
cidr() { [[ $1 =~ /([0-9]|[12][0-9]|3[012])$ ]] && ipv4 "${1%/*}"; }

[[ $(uname -s -m) == 'Linux x86_64' ]] || die 'Only Linux x86_64 is supported'
ipv4 "$node_ip" && [[ $node_ip != 0.0.0.0 ]] || die 'Specify a concrete local IPv4 with --node-ip'
api_address=${api_address:-$node_ip}
ipv4 "$api_address" || die 'Invalid --api-address'
cidr "$pod_cidr" && cidr "$service_cidr" || die 'Invalid pod or service CIDR'
if [[ -z $node_name ]]; then
  node_name=$(hostname)
  node_name=${node_name,,}
fi
[[ $node_name =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || die 'Invalid node name'
for san in "${sans[@]}"; do
  [[ $san =~ ^[A-Za-z0-9][A-Za-z0-9.:-]*$ || ($san == ::* && $san =~ ^[0-9A-Fa-f:]+$) ]] || die "Invalid API SAN: $san"
done
for number in "$ready_retries" "$inotify_instances" "$inotify_watches"; do
  [[ $number =~ ^[1-9][0-9]{0,8}$ ]] || die "Expected positive integer: $number"
done
[[ $ready_delay =~ ^(0|[1-9][0-9]{0,8})$ && $chart_timeout =~ ^[1-9][0-9]*[smh]$ ]] || die 'Invalid delay or chart timeout'

bin=/usr/local/bin
conf_dir=/etc/k0s
conf=$conf_dir/k0s.yaml
data=/var/lib/k0s
unit=/etc/systemd/system/k0scontroller.service
inotify=/etc/sysctl.d/99-k0s-inotify.conf
bash_dir=/etc/bash_completion.d
zsh_dir=/usr/local/share/zsh/site-functions

for cmd in awk chmod cmp curl getent hostname install mktemp rm sha256sum tar timeout; do
  command -v "$cmd" >/dev/null || die "Required command not found: $cmd"
done

if ! $check_only; then
  ((EUID == 0)) || die 'Run the installation as root (or use --check-only)'
  for cmd in flock id ip runuser sleep sysctl systemctl; do
    command -v "$cmd" >/dev/null || die "Required command not found: $cmd"
  done
  [[ -d /run/systemd/system ]] || die 'systemd must be running on the target'
  exec 9>/run/lock/k0s-standalone-install.lock
  flock -n 9 || die 'Another standalone installation is in progress'
  for path in "$unit" /etc/systemd/system/k0sworker.service "$conf" "$data" "$bin/k0s"; do
    ! exists "$path" || die "Existing or partial k0s installation: $path"
  done
  units=$(systemctl list-unit-files --no-legend --no-pager)
  if awk '$1 == "k0scontroller.service" || $1 == "k0sworker.service" { found=1 } END { exit !found }' <<<"$units"; then
    die 'A k0s systemd unit is already registered'
  fi
  local_addresses=$(ip -o -4 addr show)
  for addr in "$node_ip" "$api_address"; do
    [[ $addr == 0.0.0.0 ]] || awk -v ip="$addr" '{ split($4,a,"/"); if (a[1] == ip) found=1 } END { exit !found }' <<<"$local_addresses" || die "IPv4 address is not assigned locally: $addr"
  done
  if [[ -z $admin_user ]]; then admin_user=${SUDO_USER:-$(id -un)}; fi
  passwd_entry=$(getent passwd "$admin_user") || die "User not found: $admin_user"
  if [[ -z $admin_group ]]; then admin_group=$(id -gn -- "$admin_user"); fi
  getent group "$admin_group" >/dev/null || die "Group not found: $admin_group"
  IFS=: read -r _ _ _ _ _ admin_home _ <<<"$passwd_entry"
  [[ $admin_home == /* && -d $admin_home ]] || die "Home directory does not exist: $admin_home"
  as_admin() { runuser -u "$admin_user" -g "$admin_group" -- "$@"; }
  kube_dir=$admin_home/.kube
  kubeconfig=$kube_dir/config
  check_user_file() {
    local dir=$1 file=$2
    ! exists "$file" || die "Refusing to overwrite: $file"
    [[ ! -L $dir ]] || die "Refusing to use a symlink: $dir"
    if [[ -d $dir ]]; then
      as_admin test -w "$dir" && as_admin test -x "$dir" || die "Directory is not writable by $admin_user: $dir"
    else
      ! exists "$dir" && as_admin test -w "$admin_home" && as_admin test -x "$admin_home" || die "Cannot create $dir as $admin_user"
    fi
  }
  check_user_file "$kube_dir" "$kubeconfig"
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/k0s-standalone.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'printf "ERROR: line %s failed (exit %s); inspect the last step above.\n" "$LINENO" "$?" >&2' ERR

download_progress=()
if [[ -t 2 ]]; then
  download_progress=(--no-silent --progress-bar)
fi

for artifact in "${artifacts[@]}"; do
  log "Downloading $artifact: ${artifact_url[$artifact]}"
  http --fail --max-time "$probe_timeout" --output "$tmp/$artifact.sha256" "${checksum_url[$artifact]}" || die "Cannot download ${checksum_url[$artifact]}; run checker_k0s_preflight.sh"
  http "${download_progress[@]}" --fail --max-time "$download_timeout" --output "$tmp/$artifact.download" "${artifact_url[$artifact]}" || die "Cannot download ${artifact_url[$artifact]}; run checker_k0s_preflight.sh"
  verify_artifact "$artifact" "$tmp/$artifact.download" "$tmp/$artifact.sha256" || die "SHA256 verification failed: $artifact"
done
install -m 0755 -- "$tmp/k0s.download" "$tmp/k0s"
install -m 0755 -- "$tmp/kubectl.download" "$tmp/kubectl"
install -m 0555 -- "$tmp/argocd.download" "$tmp/argocd"
prepare_helm "$tmp/helm.download" "$tmp/helm" || die 'Cannot extract Helm binary'
log "Downloading OpenEBS $openebs_version from $openebs_repo"
pull_openebs "$tmp/helm" "$tmp" || die 'Cannot download OpenEBS; run checker_k0s_preflight.sh'

log 'Rendering and validating local k0s configuration, charts and completions'
{
  cat <<EOF
apiVersion: k0s.k0sproject.io/v1beta1
kind: ClusterConfig
metadata:
  name: k0s
  namespace: kube-system
spec:
  api:
    address: "$api_address"
    ca:
      certificatesExpireAfter: 8760h0m0s
      expiresAfter: 876000h0m0s
    k0sApiPort: 9443
    port: 6443
    sans:
EOF
  printf '    - "%s"\n' "$node_ip" "${sans[@]}"
  cat <<EOF
  controllerManager: {}
  installConfig:
    users:
      etcdUser: etcd
      kineUser: kube-apiserver
      konnectivityUser: konnectivity-server
      kubeAPIserverUser: kube-apiserver
      kubeSchedulerUser: kube-scheduler
  konnectivity:
    adminPort: 8133
    agentPort: 8132
  network:
    clusterDomain: cluster.local
    dualStack:
      enabled: false
    kubeProxy:
      iptables:
        minSyncPeriod: 0s
        syncPeriod: 0s
      ipvs:
        minSyncPeriod: 0s
        syncPeriod: 0s
        tcpFinTimeout: 0s
        tcpTimeout: 0s
        udpTimeout: 0s
      metricsBindAddress: 0.0.0.0:10249
      mode: iptables
      nftables:
        minSyncPeriod: 0s
        syncPeriod: 0s
    kuberouter:
      autoMTU: true
      hairpin: Enabled
      metricsPort: 8080
    nodeLocalLoadBalancing:
      enabled: false
      envoyProxy:
        apiServerBindPort: 7443
        konnectivityServerBindPort: 7132
      type: EnvoyProxy
    podCIDR: "$pod_cidr"
    provider: kuberouter
    serviceCIDR: "$service_cidr"
  scheduler: {}
  storage:
    etcd:
      ca:
        certificatesExpireAfter: 8760h0m0s
        expiresAfter: 876000h0m0s
      peerAddress: "$node_ip"
    type: etcd
  telemetry:
    enabled: false
EOF
} >"$tmp/k0s.yaml"
"$tmp/k0s" config validate --config "$tmp/k0s.yaml"

openebs_values >"$tmp/openebs-values.yaml"
render_openebs "$tmp/helm" "$tmp" >/dev/null
for tool in k0s kubectl; do
  for shell in bash zsh; do
    "$tmp/$tool" completion "$shell" >"$tmp/$tool.$shell"
    [[ -s $tmp/$tool.$shell ]] || die "Empty completion: $tool $shell"
  done
done

if $check_only; then
  log 'Downloads and configuration checks passed; no installation performed'
  exit 0
fi

cat >"$tmp/inotify.conf" <<EOF
fs.inotify.max_user_instances = $inotify_instances
fs.inotify.max_user_watches = $inotify_watches
EOF
cat >"$tmp/k0scontroller.service" <<EOF
[Unit]
Description=k0s - Zero Friction Kubernetes
Documentation=https://docs.k0sproject.io
ConditionFileIsExecutable=$bin/k0s
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=5
StartLimitBurst=10

[Service]
ExecStart=$bin/k0s controller --config=$conf --data-dir=$data --verbose=true --enable-metrics-scraper=true --enable-worker=true --no-taints=true
Delegate=yes
KillMode=process
LimitCORE=infinity
TasksMax=infinity
TimeoutStartSec=0
LimitNOFILE=999999
SyslogIdentifier=k0s-controller
Restart=on-failure
RestartSec=120s

[Install]
WantedBy=multi-user.target
EOF

# Do not replace unrelated tools or local configuration. Identical files are reused.
check_dest() {
  local src=$1 dest=$2
  if exists "$dest"; then
    [[ -f $dest && ! -L $dest ]] && cmp -s -- "$src" "$dest" || die "Refusing to overwrite: $dest"
  fi
}
put_new() {
  local mode=$1 src=$2 dest=$3
  check_dest "$src" "$dest"
  if ! exists "$dest"; then install -o root -g root -m "$mode" -T -- "$src" "$dest"; fi
}
ensure_dir() {
  if ! [[ -d $1 ]]; then
    install -d -o root -g root -m 0755 -- "$1"
  fi
}
for dir in "$bin" "$conf_dir" "$bash_dir" "$zsh_dir"; do
  if exists "$dir"; then [[ -d $dir && ! -L $dir ]] || die "Not a regular directory: $dir"; fi
done
for tool in kubectl helm argocd; do
  check_dest "$tmp/$tool" "$bin/$tool"
  if exists "$bin/$tool"; then [[ -x $bin/$tool ]] || die "Not executable: $bin/$tool"; fi
done
check_dest "$tmp/inotify.conf" "$inotify"
for tool in k0s kubectl; do
  check_dest "$tmp/$tool.bash" "$bash_dir/$tool"
  check_dest "$tmp/$tool.zsh" "$zsh_dir/_$tool"
done

log 'Installing kubectl, Helm, Argo CD CLI and shell completions'
ensure_dir "$bin"
put_new 0755 "$tmp/kubectl" "$bin/kubectl"
put_new 0755 "$tmp/helm" "$bin/helm"
put_new 0555 "$tmp/argocd" "$bin/argocd"
ensure_dir "$bash_dir"
ensure_dir "$zsh_dir"
for tool in k0s kubectl; do
  put_new 0644 "$tmp/$tool.bash" "$bash_dir/$tool"
  put_new 0644 "$tmp/$tool.zsh" "$zsh_dir/_$tool"
done

log 'Installing k0s configuration and systemd unit; k0s will pull its images from registries'
ensure_dir "$conf_dir"
put_new 0644 "$tmp/inotify.conf" "$inotify"
sysctl -p "$inotify"
put_new 0755 "$tmp/k0s" "$bin/k0s"
put_new 0644 "$tmp/k0s.yaml" "$conf"
"$bin/k0s" install controller --config="$conf" --data-dir="$data" --enable-metrics-scraper=true --enable-worker=true --no-taints=true
# Replace only the unit just generated by k0s install with the role's service settings.
install -o root -g root -m 0644 -T -- "$tmp/k0scontroller.service" "$unit"
systemctl daemon-reload
systemctl enable --now k0scontroller.service

wait_for() {
  local description=$1 attempt
  shift
  log "Waiting for $description"
  for ((attempt = 1; attempt <= ready_retries; attempt++)); do
    if "$@"; then return 0; fi
    if ((attempt < ready_retries)); then sleep "$ready_delay"; fi
  done
  printf 'ERROR: Timeout waiting for %s; inspect: journalctl -u k0scontroller -b\n' "$description" >&2
  return 1
}
api_ready() {
  local status
  status=$("$bin/k0s" kubectl get --raw=/readyz --request-timeout=5s 2>/dev/null) && [[ $status == ok ]]
}
node_ready() {
  local status query
  query='{.status.conditions[?(@.type=="Ready")].status}{"|"}{.spec.unschedulable}{"|"}{range .spec.taints[*]}{.effect}{" "}{end}'
  status=$("$bin/k0s" kubectl get node "$node_name" -o "jsonpath=$query" --request-timeout=5s 2>/dev/null) || return 1
  [[ $status == 'True||'* || $status == 'True|false|'* ]] && [[ $status != *'NoSchedule '* && $status != *'NoExecute '* ]]
}
unset KUBECONFIG
wait_for 'Kubernetes API (/readyz)' api_ready || exit 1

log "Exporting admin kubeconfig to $kubeconfig"
"$bin/k0s" kubeconfig admin >"$tmp/admin.conf"
[[ -s $tmp/admin.conf ]] || die 'Empty admin kubeconfig'
write_user_file() {
  local mask=$1 src=$2 dest=$3
  # Drop privileges before touching a path under the user's home; never clobber a file.
  as_admin /bin/bash -e -c 'umask 027; mkdir -p -- "${2%/*}"; umask "$1"; set -o noclobber; cat > "$2"' _ "$mask" "$dest" <"$src"
}
write_user_file 077 "$tmp/admin.conf" "$kubeconfig"

cluster_summary() {
  local rc=0
  local -a kubectl=("$bin/kubectl" --kubeconfig "$tmp/admin.conf" --request-timeout=5s)
  log 'Cluster status: nodes'
  "${kubectl[@]}" get nodes -o wide || rc=1
  log 'Cluster status: kube-system pods'
  "${kubectl[@]}" -n kube-system get pods -o wide || rc=1
  log 'Cluster status: OpenEBS pods'
  "${kubectl[@]}" -n openebs get pods -o wide || rc=1
  log 'Cluster status: openebs-hostpath StorageClass'
  "${kubectl[@]}" get storageclass openebs-hostpath || rc=1
  return "$rc"
}

log "Installing OpenEBS $openebs_version and waiting for the release (timeout: $chart_timeout)"
helm_status=0
"$tmp/helm" install openebs "$tmp/openebs-$openebs_version.tgz" --namespace openebs --create-namespace \
  --kubeconfig "$tmp/admin.conf" --wait --wait-for-jobs --timeout "$chart_timeout" -f "$tmp/openebs-values.yaml" || helm_status=$?
if ((helm_status != 0)); then
  printf 'ERROR: OpenEBS installation failed (Helm exit code: %s)\n' "$helm_status" >&2
  cluster_summary || :
  exit "$helm_status"
fi

node_status=0
wait_for "Ready and schedulable node $node_name" node_ready || node_status=$?
summary_status=0
cluster_summary || summary_status=$?
if ((node_status != 0)); then exit "$node_status"; fi
((summary_status == 0)) || die 'Could not verify final cluster status; see the errors above'
log "Installation complete. Admin kubeconfig: $kubeconfig"
log 'Start a new shell for completions. Ingress and the Argo CD server are not installed.'
