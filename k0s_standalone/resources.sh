#!/usr/bin/env bash
# Shared configuration for install.sh and checker_k0s_preflight.sh.
k0s_version=${K0S_VERSION:-v1.36.4+k0s.1}
kubectl_version=${KUBECTL_VERSION:-${k0s_version%%+*}}
helm_version=${HELM_VERSION:-v3.22.1}
argocd_version=${ARGOCD_VERSION:-v3.5.6}
openebs_version=${OPENEBS_VERSION:-3.9.0}
openebs_repo=https://openebs.github.io/charts
connect_timeout=${K0S_CONNECT_TIMEOUT:-8}
probe_timeout=${K0S_PROBE_TIMEOUT:-20}
download_timeout=${K0S_DOWNLOAD_TIMEOUT:-300}

validate_resources() {
    local version value
    [[ $k0s_version =~ ^v[0-9]+\.[0-9]+\.[0-9]+\+k0s\.[0-9]+$ && $helm_version =~ ^v3\.[0-9]+\.[0-9]+$ ]] || die 'Invalid k0s or Helm 3 version'
    for version in "$kubectl_version" "$argocd_version" "v$openebs_version"; do
        [[ $version =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Invalid version: $version"
    done
    for value in "$connect_timeout" "$probe_timeout" "$download_timeout"; do
        [[ $value =~ ^[1-9][0-9]{0,5}$ ]] || die "Invalid network timeout (expected seconds): $value"
    done
}

artifacts=(k0s kubectl helm argocd)
declare -A artifact_name=(
    [k0s]=k0s-$k0s_version-amd64
    [kubectl]=kubectl
    [helm]=helm-$helm_version-linux-amd64.tar.gz
    [argocd]=argocd-linux-amd64
)
declare -A artifact_url=(
    [k0s]=https://github.com/k0sproject/k0s/releases/download/$k0s_version/${artifact_name[k0s]}
    [kubectl]=https://dl.k8s.io/release/$kubectl_version/bin/linux/amd64/kubectl
    [helm]=https://get.helm.sh/${artifact_name[helm]}
    [argocd]=https://github.com/argoproj/argo-cd/releases/download/$argocd_version/${artifact_name[argocd]}
)
declare -A checksum_url=(
    [k0s]=https://github.com/k0sproject/k0s/releases/download/$k0s_version/sha256sums.txt
    [kubectl]=${artifact_url[kubectl]}.sha256
    [helm]=${artifact_url[helm]}.sha256sum
    [argocd]=https://github.com/argoproj/argo-cd/releases/download/$argocd_version/cli_checksums.txt
)

http() {
    curl -q --silent --show-error --proto '=https' --proto-redir '=https' \
        --connect-timeout "$connect_timeout" --location --max-redirs 8 "$@"
}

verify_artifact() {
    local tool=$1 file=$2 sums=$3 hash
    # Publishers use either a named SHA256 list or a file containing just the digest.
    hash=$(awk -v name="${artifact_name[$tool]}" -v tool="$tool" '
        { sub(/\r$/, "") }
        $2 == name || $2 == "*" name || (NF == 1 && (tool == "kubectl" || tool == "helm")) { hash=$1; n++ }
        END { if (n != 1) exit 1; print hash }
    ' "$sums") || return 1
    [[ $hash =~ ^[A-Fa-f0-9]{64}$ ]] || return 1
    printf '%s  %s\n' "${hash,,}" "$file" | sha256sum --check --strict
}

prepare_helm() {
    local archive=$1 target=$2
    tar -xOzf "$archive" linux-amd64/helm > "$target" && [[ -s $target ]] && chmod 0755 "$target"
}

pull_openebs() {
    local helm=$1 dest=$2
    HELM_CONFIG_HOME=$dest/helm-config HELM_CACHE_HOME=$dest/helm-cache HELM_DATA_HOME=$dest/helm-data \
        timeout "$download_timeout" "$helm" pull openebs --repo "$openebs_repo" \
        --version "$openebs_version" --destination "$dest"
}

openebs_values() {
    cat <<'EOF'
localprovisioner:
  hostpathClass:
    enabled: true
    isDefaultClass: false
EOF
}

render_openebs() {
    "$1" template openebs "$2/openebs-$openebs_version.tgz" --namespace openebs \
        --kube-version "${k0s_version%%+*}" -f "$2/openebs-values.yaml"
}
