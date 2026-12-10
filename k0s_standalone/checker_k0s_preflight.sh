#!/usr/bin/env bash
# Keep checking after individual failures. Exit 1 if any required check failed.
set -uo pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C

die() { printf 'ERROR: %s\n' "$*" >&2; exit 2; }
case ${1:-} in
    -h|--help)
        printf '%s\n' 'Usage: checker_k0s_preflight.sh' \
            'Checks HTTPS downloads and image manifests for the versions in resources.sh.' \
            'Downloads CLI files and the OpenEBS chart to a temporary directory, but installs nothing.' \
            'Exit status: 0 checks passed, 1 failures/incomplete checks, 2 local error.'
        exit 0 ;;
esac
(($# == 0)) || die 'Unknown arguments; see --help'
[[ $(uname -s -m) == 'Linux x86_64' ]] || die 'Run on Linux x86_64'
# shellcheck source=resources.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/resources.sh" || die 'Cannot load resources.sh'
validate_resources
for cmd in awk chmod curl mktemp python3 rm sha256sum sort tar timeout; do
    command -v "$cmd" >/dev/null || die "Required command not found: $cmd"
done

tmp=$(mktemp -d "${TMPDIR:-/tmp}/k0s-preflight.XXXXXXXX") || die 'Cannot create temporary directory'
trap 'rm -rf -- "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
passed=0 failed=0 incomplete=0
problems=()
report() {
    local state=$1 item=$2 detail=${3:-}
    case $state in
        OK) ((passed+=1)); printf '✓ OK    ' ;;
        FALSE) ((failed+=1)); printf '✗ FALSE '; problems+=("$item") ;;
        SKIP) ((incomplete+=1)); printf '– SKIP  '; problems+=("$item") ;;
    esac
    printf '%s%s\n' "$item" "${detail:+ ($detail)}"
}

# Capture HTTP status and redirect destination even on failures. Do not print
# signed redirect query strings, credentials or registry token responses.
probe() {
    local url=$1 dest=$2 limit=$3 result
    shift 3
    curl_rc=0
    result=$(http --max-time "$limit" --output "$dest" --write-out '%{http_code} %{url_effective}' \
        "$@" -- "$url" 2>"$tmp/curl.err") || curl_rc=$?
    status=${result%% *}
    effective=${result#* }
    effective=${effective%%\?*}
    effective=${effective%%\#*}
    detail="HTTP ${status:-000}, curl=$curl_rc"
    if [[ -n $effective && $effective != "${url%%\?*}" ]]; then detail+="; redirect: $effective"; fi
    ((curl_rc == 0)) && [[ $status == 2[0-9][0-9] ]]
}

download_check() {
    local item=$1 url=$2 dest=$3 limit=$4
    if probe "$url" "$dest" "$limit"; then
        report OK "$item: $url" "$detail"
    else
        report FALSE "$item: $url" "$detail"
        return 1
    fi
}

printf 'k0s %s | kubectl %s | Helm %s | Argo CD CLI %s | OpenEBS %s\n\n' \
    "$k0s_version" "$kubectl_version" "$helm_version" "$argocd_version" "$openebs_version"
declare -A verified=()
for tool in "${artifacts[@]}"; do
    sums_ok=false file_ok=false
    download_check "$tool checksum" "${checksum_url[$tool]}" "$tmp/$tool.sha256" "$probe_timeout" && sums_ok=true
    download_check "$tool download" "${artifact_url[$tool]}" "$tmp/$tool.download" "$download_timeout" && file_ok=true
    if $sums_ok && $file_ok; then
        if verify_artifact "$tool" "$tmp/$tool.download" "$tmp/$tool.sha256" >/dev/null; then
            report OK "$tool SHA256"
            verified[$tool]=yes
        else
            report FALSE "$tool SHA256" 'checksum mismatch or unrecognized checksum file'
        fi
    fi
done

download_check 'OpenEBS repo index' "$openebs_repo/index.yaml" /dev/null "$download_timeout"
chart_item="OpenEBS $openebs_version chart: $openebs_repo"
: > "$tmp/images"
k0s_list_ok=false openebs_list_ok=false
if [[ ${verified[k0s]:-} == yes ]]; then
    if chmod 0755 "$tmp/k0s.download" && timeout "$probe_timeout" "$tmp/k0s.download" airgap list-images >"$tmp/k0s-images" &&
        awk '/^[[:alnum:]][[:alnum:]_.\/+:@-]*$/ { print }' "$tmp/k0s-images" >"$tmp/k0s-refs" && [[ -s $tmp/k0s-refs ]]; then
        report OK 'k0s image list'
        cat "$tmp/k0s-refs" >> "$tmp/images"
        k0s_list_ok=true
    else
        report FALSE 'k0s image list' 'could not discover images from the selected k0s binary'
    fi
else
    report SKIP 'k0s image list' 'no verified k0s binary'
fi

if [[ ${verified[helm]:-} == yes ]] && prepare_helm "$tmp/helm.download" "$tmp/helm"; then
    if pull_openebs "$tmp/helm" "$tmp"; then
        report OK "$chart_item"
        openebs_values > "$tmp/openebs-values.yaml"
        if render_openebs "$tmp/helm" "$tmp" >"$tmp/openebs-rendered.yaml" &&
            awk '
                function image(s) {
                    sub(/^[^:]*:[[:space:]]*/, "", s)
                    gsub(/["\047]/, "", s)
                    sub(/[[:space:]]+.*/, "", s)
                    if (s ~ /^[[:alnum:]][[:alnum:]_.\/+:@-]*$/) print s
                }
                /^[[:space:]]*(-[[:space:]]+)?image:[[:space:]]/ { image($0) }
                /^[[:space:]]*(-[[:space:]]+)?name:[[:space:]]/ { env_image=($0 ~ /IMAGE["\047]?[[:space:]]*$/) }
                env_image && /^[[:space:]]+value:[[:space:]]/ { image($0); env_image=0 }
                /^[[:space:]]+[[:alnum:]_]+_IMAGE:[[:space:]]/ { image($0) }
            ' "$tmp/openebs-rendered.yaml" >"$tmp/openebs-refs" && [[ -s $tmp/openebs-refs ]]; then
            report OK 'OpenEBS image list'
            cat "$tmp/openebs-refs" >> "$tmp/images"
            openebs_list_ok=true
        else
            report FALSE 'OpenEBS image list' 'could not render the chart or discover images'
        fi
    else
        report FALSE "$chart_item" 'Helm pull failed; see Helm error above for the URL or version'
        report SKIP 'OpenEBS image list' 'chart unavailable'
    fi
else
    report SKIP "$chart_item" 'no verified runnable Helm binary'
    report SKIP 'OpenEBS image list' 'chart unavailable'
fi

check_image() {
    local ref=$1 host first repo tag url item challenge realm service scope token rval
    local realm_re='realm="([^"]+)"' service_re='service="([^"]+)"' scope_re='scope="([^"]+)"'
    local accept='Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json'
    first=${ref%%/*}
    if [[ $ref == */* && ( $first == *.* || $first == *:* ) ]]; then
        host=$first; repo=${ref#*/}
    else
        host=registry-1.docker.io; repo=$ref
    fi
    case $host in docker.io|index.docker.io) host=registry-1.docker.io ;; esac
    if [[ $repo == *@* ]]; then
        tag=${repo##*@}; repo=${repo%@*}
        repo=${repo%:*}
    elif [[ ${repo##*/} == *:* ]]; then
        tag=${repo##*:}; repo=${repo%:*}
    else
        tag=latest
    fi
    if [[ $host == registry-1.docker.io && $repo != */* ]]; then repo=library/$repo; fi
    url="https://$host/v2/$repo/manifests/$tag"
    item="image $ref: $url"
    if probe "$url" /dev/null "$probe_timeout" --head --header "$accept" --dump-header "$tmp/headers"; then
        report OK "$item" "$detail"
        return
    fi
    if ((curl_rc != 0)) || [[ $status != 401 ]]; then
        report FALSE "$item" "$detail"
        return
    fi
    challenge=$(awk 'tolower($0) ~ /^www-authenticate:[[:space:]]*bearer / { sub(/\r$/, ""); line=$0 } END { print line }' "$tmp/headers")
    if [[ ! $challenge =~ $realm_re ]]; then
        report FALSE "$item" 'HTTP 401 without a Bearer authentication endpoint'
        return
    fi
    realm=${BASH_REMATCH[1]}
    if [[ $realm != https://* || $realm == *[[:space:]]* || ${realm#https://} == *@* ]]; then
        report FALSE "$item" 'invalid HTTPS token endpoint in authentication challenge'
        return
    fi
    service= scope="repository:$repo:pull"
    if [[ $challenge =~ $service_re ]]; then service=${BASH_REMATCH[1]}; fi
    if [[ $challenge =~ $scope_re ]]; then scope=${BASH_REMATCH[1]}; fi
    local auth_args=(--get --data-urlencode "scope=$scope")
    if [[ -n $service ]]; then auth_args+=(--data-urlencode "service=$service"); fi
    if probe "$realm" "$tmp/token.json" "$probe_timeout" "${auth_args[@]}"; then
        token=$(python3 -c 'import json, sys; data = json.load(sys.stdin); print(data.get("token") or data.get("access_token") or "")' < "$tmp/token.json" 2>/dev/null) || token=
        if [[ ! $token =~ ^[A-Za-z0-9._~+/=-]+$ ]]; then
            report FALSE "registry token: ${realm%%\?*}" 'response does not contain a valid token'
        else
            report OK "registry token: ${realm%%\?*}" "HTTP $status"
            printf 'Authorization: Bearer %s\n' "$token" > "$tmp/auth.header"
            if probe "$url" /dev/null "$probe_timeout" --head --header "$accept" --header "@$tmp/auth.header"; then
                report OK "$item" "$detail"
            else
                report FALSE "$item" "$detail"
            fi
            rm -f -- "$tmp/token.json" "$tmp/auth.header"
            return
        fi
    else
        report FALSE "registry token: ${realm%%\?*}" "HTTP ${status:-000}, curl=$curl_rc"
    fi
    report SKIP "$item" 'could not obtain a registry token'
    rm -f -- "$tmp/token.json"
}

printf '\nImage registry probes (OCI manifests, not layers):\n'
if ! $k0s_list_ok || ! $openebs_list_ok; then
    # Keep basic connectivity diagnostics available even if a download was blocked.
    for url in https://registry.k8s.io/v2/ https://registry-1.docker.io/v2/ https://auth.docker.io/token; do
        if probe "$url" /dev/null "$probe_timeout" || { ((curl_rc == 0)) && [[ $status == 401 ]]; }; then
            report OK "registry endpoint: $url" "$detail; connectivity only"
        else
            report FALSE "registry endpoint: $url" "$detail; connectivity only"
        fi
    done
fi
sort -u "$tmp/images" > "$tmp/images.sorted" || die 'Cannot sort image references'
while IFS= read -r image; do check_image "$image"; done < "$tmp/images.sorted"

printf '\nSummary: %d OK, %d FALSE, %d SKIP\n' "$passed" "$failed" "$incomplete"
if ((failed || incomplete)); then
    printf '%s\n' 'FAIL: resolve failed checks and rerun. Checks needing attention:'
    printf ' - %s\n' "${problems[@]}"
    exit 1
fi
printf '%s\n' 'PASS: all tested endpoints are accessible from this shell.' \
    'Image layers/blob CDNs and systemd service proxy settings are not tested.'
