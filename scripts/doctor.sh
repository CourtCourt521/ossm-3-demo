#!/bin/bash
#
# doctor.sh - diagnoses any OSSM3 (sail-operator based Istio) install on the
# current cluster, sidecar or ambient, regardless of CR names/namespaces used.
# It discovers what's installed rather than assuming this repo's demo layout.
#
# Usage: ./scripts/doctor.sh
#
# Produces a colored pass/warn/fail report on stdout, and saves a support
# bundle (plain-text report + describe/logs for anything failing) under
# ./doctor-reports/<timestamp>/.

NC='\033[0m'          # Text Reset
BGreen='\033[1;32m'   # Green
BYellow='\033[1;33m'  # Yellow
BRed='\033[1;31m'     # Red
BBlue='\033[1;34m'    # Blue

for bin in oc jq; do
    if ! command -v "$bin" >/dev/null 2>&1; then
        echo "Error: '$bin' is required but was not found in PATH."
        exit 1
    fi
done

if ! oc whoami >/dev/null 2>&1; then
    echo "Error: not logged into an OpenShift cluster. Run 'oc login' first."
    exit 1
fi

TIMESTAMP=$(date +%Y%m%d-%H%M%S)
OUT_DIR="./doctor-reports/${TIMESTAMP}"
BUNDLE_DIR="${OUT_DIR}/bundle"
REPORT_FILE="${OUT_DIR}/report.txt"
mkdir -p "$BUNDLE_DIR"

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

pass() { echo -e "${BGreen}[PASS]${NC} $1"; echo "[PASS] $1" >> "$REPORT_FILE"; PASS_COUNT=$((PASS_COUNT+1)); }
warn() { echo -e "${BYellow}[WARN]${NC} $1"; echo "[WARN] $1" >> "$REPORT_FILE"; WARN_COUNT=$((WARN_COUNT+1)); }
fail() { echo -e "${BRed}[FAIL]${NC} $1"; echo "[FAIL] $1" >> "$REPORT_FILE"; FAIL_COUNT=$((FAIL_COUNT+1)); }
info() { echo -e "${BBlue}[INFO]${NC} $1"; echo "[INFO] $1" >> "$REPORT_FILE"; }
section() { echo -e "\n${BBlue}== $1 ==${NC}"; echo -e "\n== $1 ==" >> "$REPORT_FILE"; }

# Reads a status condition's value out of a JSON object already in hand.
cond_status() {
    echo "$1" | jq -r --arg c "$2" '.status.conditions[]? | select(.type==$c) | .status'
}

# Dumps `oc describe` for a failing resource into the bundle. ns may be empty for cluster-scoped resources.
collect_describe() {
    local resource="$1" name="$2" ns="$3"
    local ns_flag=()
    [ -n "$ns" ] && ns_flag=(-n "$ns")
    local dest="${BUNDLE_DIR}/${ns:-cluster}_${resource//\//_}_${name}.describe.txt"
    oc describe "$resource" "$name" "${ns_flag[@]}" > "$dest" 2>&1
}

# Dumps `oc describe` and container logs (current + previous) for a failing pod.
collect_pod_diagnostics() {
    local name="$1" ns="$2"
    local dest="${BUNDLE_DIR}/${ns}_${name}"
    mkdir -p "$dest"
    oc describe pod "$name" -n "$ns" > "${dest}/describe.txt" 2>&1
    local containers
    containers=$(oc get pod "$name" -n "$ns" -o jsonpath='{.spec.containers[*].name}' 2>/dev/null)
    for c in $containers; do
        oc logs "$name" -n "$ns" -c "$c" --tail=200 > "${dest}/logs-${c}.txt" 2>&1
        oc logs "$name" -n "$ns" -c "$c" --tail=200 --previous > "${dest}/logs-${c}-previous.txt" 2>/dev/null
    done
}

# Checks a single namespaced resource's status condition by name.
check_condition() {
    local label="$1" resource="$2" name="$3" ns="$4" cond="$5"
    local json
    if ! json=$(oc get "$resource" "$name" -n "$ns" -o json 2>&1); then
        fail "${label} — ${resource}/${name} not found in namespace ${ns}"
        return
    fi
    local status
    status=$(cond_status "$json" "$cond")
    if [ "$status" == "True" ]; then
        pass "${label} is ${cond}"
    else
        fail "${label} — condition ${cond} is '${status:-missing}' (expected True)"
        collect_describe "$resource" "$name" "$ns"
    fi
}

# Finds daemonsets by label selector (rather than assuming a fixed name) and checks rollout.
check_daemonsets_by_label() {
    local label="$1" selector="$2" ns="$3"
    local json count
    json=$(oc get daemonset -n "$ns" -l "$selector" -o json 2>/dev/null)
    count=$(echo "${json:-{}}" | jq '.items | length' 2>/dev/null)
    if [ "${count:-0}" -eq 0 ]; then
        fail "${label} — no daemonset matching '${selector}' found in namespace ${ns}"
        return
    fi
    local ds dname desired ready
    while read -r ds; do
        dname=$(echo "$ds" | jq -r '.metadata.name')
        desired=$(echo "$ds" | jq -r '.status.desiredNumberScheduled // 0')
        ready=$(echo "$ds" | jq -r '.status.numberReady // 0')
        if [ "$desired" != "0" ] && [ "$desired" == "$ready" ]; then
            pass "${label}: ${dname} — ${ready}/${desired} pods ready"
        else
            fail "${label}: ${dname} — only ${ready}/${desired} pods ready"
            collect_describe daemonset "$dname" "$ns"
        fi
    done < <(echo "$json" | jq -c '.items[]')
}

# Checks pod health in a namespace. expect_mode (sidecar|ambient|"") adds mode-specific checks.
check_pods_ready() {
    local ns="$1" expect_mode="${2:-}"
    local json total
    if ! json=$(oc get pods -n "$ns" -o json 2>&1); then
        fail "Namespace '${ns}' not found or inaccessible"
        return
    fi
    total=$(echo "$json" | jq '.items | length')
    if [ "$total" -eq 0 ]; then
        warn "No pods found in namespace '${ns}'"
        return
    fi
    local bad=0 name phase ready_containers total_containers has_proxy
    while IFS=$'\t' read -r name phase ready_containers total_containers has_proxy; do
        if [ "$phase" != "Running" ] && [ "$phase" != "Succeeded" ]; then
            fail "Pod ${ns}/${name} phase is ${phase}"
            collect_pod_diagnostics "$name" "$ns"
            bad=1
            continue
        fi
        if [ "$ready_containers" != "$total_containers" ]; then
            fail "Pod ${ns}/${name} is not fully ready (${ready_containers}/${total_containers})"
            collect_pod_diagnostics "$name" "$ns"
            bad=1
            continue
        fi
        if [ "$expect_mode" == "sidecar" ] && [ "$phase" == "Running" ] && [ "$has_proxy" != "true" ]; then
            warn "Pod ${ns}/${name} is in a sidecar-injection namespace but has no istio-proxy container — sidecar may be missing (try restarting the pod after labeling the namespace)"
        fi
    done < <(echo "$json" | jq -r '
        .items[] | . as $p
        | (($p.spec.initContainers // []) | map(select(.restartPolicy=="Always"))) as $sidecars
        | (($p.status.initContainerStatuses // []) | map(select(.name as $n | $sidecars | map(.name) | index($n) != null))) as $sidecar_statuses
        | (($p.status.containerStatuses // []) | map(select(.ready==true)) | length) as $main_ready
        | (($sidecar_statuses | map(select(.ready==true)) | length)) as $sidecar_ready
        | (($p.spec.containers | length) + ($sidecars | length)) as $total
        | ((($p.spec.containers // []) + ($p.spec.initContainers // [])) | map(.name) | index("istio-proxy") != null) as $has_proxy
        | [$p.metadata.name, $p.status.phase, ($main_ready + $sidecar_ready), $total, $has_proxy] | @tsv')
    if [ "$bad" -eq 0 ]; then
        pass "All pods in namespace '${ns}' are Running/Ready (${total} pod(s))"
    fi
}

dedup_array() {
    printf '%s\n' "$@" | grep -v '^$' | sort -u
}

echo "OSSM3 Doctor - $(date)"
echo "Report and support bundle will be saved to: ${OUT_DIR}"
{
    echo "OSSM3 Doctor report"
    echo "Generated: $(date)"
} > "$REPORT_FILE"

section "Prerequisites"
if oc get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
    pass "Kubernetes Gateway API CRDs are installed"
else
    info "Kubernetes Gateway API CRDs not installed (only needed if ingress uses the Gateway API)"
fi

section "Control plane discovery"
ISTIO_JSON=$(oc get istios.sailoperator.io -o json 2>/dev/null)
ISTIO_COUNT=$(echo "${ISTIO_JSON:-{}}" | jq '.items | length' 2>/dev/null)
declare -a CONTROL_NAMESPACES=()
declare -a REVISION_NAMES=()
if [ -z "$ISTIO_JSON" ] || [ "${ISTIO_COUNT:-0}" -eq 0 ]; then
    fail "No Istio control plane (istios.sailoperator.io) found on this cluster — is OSSM3 installed?"
else
    mapfile -t ISTIO_ITEMS < <(echo "$ISTIO_JSON" | jq -c '.items[]')
    for item in "${ISTIO_ITEMS[@]}"; do
        name=$(echo "$item" | jq -r '.metadata.name')
        ns=$(echo "$item" | jq -r '.spec.namespace')
        profile=$(echo "$item" | jq -r '.spec.profile // "default"')
        mode_label="sidecar"
        [ "$profile" == "ambient" ] && mode_label="ambient"
        ready=$(cond_status "$item" Ready)
        if [ "$ready" == "True" ]; then
            pass "Istio '${name}' (namespace ${ns}, mode: ${mode_label}) is Ready"
        else
            fail "Istio '${name}' (namespace ${ns}, mode: ${mode_label}) — Ready condition is '${ready:-missing}'"
            collect_describe istios.sailoperator.io "$name" ""
        fi
        REVISION_NAMES+=("$name")
        CONTROL_NAMESPACES+=("$ns")

        DEPLOY_JSON=$(oc get deployment -n "$ns" -l app=istiod -o json 2>/dev/null)
        DEPLOY_COUNT=$(echo "${DEPLOY_JSON:-{}}" | jq '.items | length' 2>/dev/null)
        if [ "${DEPLOY_COUNT:-0}" -eq 0 ]; then
            fail "No istiod deployment found in namespace ${ns} for Istio '${name}'"
        else
            mapfile -t DEPLOY_ITEMS < <(echo "$DEPLOY_JSON" | jq -c '.items[]')
            for ditem in "${DEPLOY_ITEMS[@]}"; do
                dname=$(echo "$ditem" | jq -r '.metadata.name')
                check_condition "istiod deployment ${dname}" deployment "$dname" "$ns" Available
            done
        fi
    done
fi

section "CNI"
CNI_JSON=$(oc get istiocnis.sailoperator.io -o json 2>/dev/null)
CNI_COUNT=$(echo "${CNI_JSON:-{}}" | jq '.items | length' 2>/dev/null)
if [ "${CNI_COUNT:-0}" -eq 0 ]; then
    fail "No IstioCNI resource found — the CNI plugin may not be installed"
else
    mapfile -t CNI_ITEMS < <(echo "$CNI_JSON" | jq -c '.items[]')
    for item in "${CNI_ITEMS[@]}"; do
        name=$(echo "$item" | jq -r '.metadata.name')
        ns=$(echo "$item" | jq -r '.spec.namespace')
        ready=$(cond_status "$item" Ready)
        if [ "$ready" == "True" ]; then
            pass "IstioCNI '${name}' (namespace ${ns}) is Ready"
        else
            fail "IstioCNI '${name}' (namespace ${ns}) — Ready condition is '${ready:-missing}'"
            collect_describe istiocnis.sailoperator.io "$name" ""
        fi
        CONTROL_NAMESPACES+=("$ns")
        check_daemonsets_by_label "istio-cni-node" "k8s-app=istio-cni-node" "$ns"
    done
fi

section "Ambient dataplane (ZTunnel)"
ZTUNNEL_JSON=$(oc get ztunnels.sailoperator.io -o json 2>/dev/null)
ZTUNNEL_COUNT=$(echo "${ZTUNNEL_JSON:-{}}" | jq '.items | length' 2>/dev/null)
if [ "${ZTUNNEL_COUNT:-0}" -eq 0 ]; then
    info "No ZTunnel resource found (expected if every mesh instance here uses sidecar mode)"
else
    mapfile -t ZTUNNEL_ITEMS < <(echo "$ZTUNNEL_JSON" | jq -c '.items[]')
    for item in "${ZTUNNEL_ITEMS[@]}"; do
        name=$(echo "$item" | jq -r '.metadata.name')
        ns=$(echo "$item" | jq -r '.spec.namespace')
        ready=$(cond_status "$item" Ready)
        if [ "$ready" == "True" ]; then
            pass "ZTunnel '${name}' (namespace ${ns}) is Ready"
        else
            fail "ZTunnel '${name}' (namespace ${ns}) — Ready condition is '${ready:-missing}'"
            collect_describe ztunnels.sailoperator.io "$name" ""
        fi
        CONTROL_NAMESPACES+=("$ns")
        check_daemonsets_by_label "ztunnel" "app=ztunnel" "$ns"
    done
fi

section "Istio revisions"
if oc get crd istiorevisions.sailoperator.io >/dev/null 2>&1; then
    mapfile -t REV_ITEMS < <(oc get istiorevisions.sailoperator.io -o json 2>/dev/null | jq -c '.items[]?')
    if [ ${#REV_ITEMS[@]} -gt 1 ]; then
        info "${#REV_ITEMS[@]} IstioRevisions present — a canary control-plane upgrade may be in progress"
    fi
    for item in "${REV_ITEMS[@]}"; do
        name=$(echo "$item" | jq -r '.metadata.name')
        ready=$(cond_status "$item" Ready)
        if [ "$ready" == "True" ]; then
            pass "IstioRevision '${name}' is Ready"
        else
            warn "IstioRevision '${name}' — Ready condition is '${ready:-missing}'"
        fi
    done
else
    info "IstioRevision CRD not found — skipping"
fi

section "Mesh-member namespaces"
mapfile -t SIDECAR_NS < <(oc get ns -l istio-injection=enabled -o jsonpath='{.items[*].metadata.name}' 2>/dev/null | tr ' ' '\n')
for rev in "${REVISION_NAMES[@]}"; do
    mapfile -t REV_NS < <(oc get ns -l "istio.io/rev=${rev}" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null | tr ' ' '\n')
    SIDECAR_NS+=("${REV_NS[@]}")
done
mapfile -t AMBIENT_NS < <(oc get ns -l istio.io/dataplane-mode=ambient -o jsonpath='{.items[*].metadata.name}' 2>/dev/null | tr ' ' '\n')
mapfile -t SIDECAR_NS < <(dedup_array "${SIDECAR_NS[@]}")
mapfile -t AMBIENT_NS < <(dedup_array "${AMBIENT_NS[@]}")

if [ ${#SIDECAR_NS[@]} -eq 0 ] && [ ${#AMBIENT_NS[@]} -eq 0 ]; then
    warn "No namespaces found labeled for sidecar injection or ambient dataplane mode"
else
    for ns in "${SIDECAR_NS[@]}"; do
        pass "Namespace '${ns}' is enrolled for sidecar injection"
        check_pods_ready "$ns" sidecar
    done
    for ns in "${AMBIENT_NS[@]}"; do
        pass "Namespace '${ns}' is enrolled in ambient mesh"
        check_pods_ready "$ns" ambient
    done
fi

section "Control plane pods"
mapfile -t UNIQUE_CONTROL_NS < <(dedup_array "${CONTROL_NAMESPACES[@]}")
for ns in "${UNIQUE_CONTROL_NS[@]}"; do
    check_pods_ready "$ns"
done

section "Gateways"
mapfile -t GW_ITEMS < <(oc get gateways.gateway.networking.k8s.io -A -o json 2>/dev/null | jq -c '.items[]?')
for item in "${GW_ITEMS[@]}"; do
    name=$(echo "$item" | jq -r '.metadata.name')
    ns=$(echo "$item" | jq -r '.metadata.namespace')
    programmed=$(cond_status "$item" Programmed)
    waypoint=""
    [ "$(echo "$item" | jq -r '.metadata.labels["istio.io/waypoint"] // ""')" == "true" ] && waypoint=" (waypoint)"
    if [ "$programmed" == "True" ]; then
        pass "Gateway ${ns}/${name}${waypoint} is Programmed"
    else
        fail "Gateway ${ns}/${name}${waypoint} — Programmed condition is '${programmed:-missing}'"
        collect_describe gateways.gateway.networking.k8s.io "$name" "$ns"
    fi
done
if [ ${#GW_ITEMS[@]} -eq 0 ]; then
    info "No Kubernetes Gateway API Gateways found (ok if ingress only uses the legacy Istio Gateway)"
fi
LEGACY_GW_COUNT=$(oc get gateways.networking.istio.io -A -o json 2>/dev/null | jq '.items | length' 2>/dev/null)
if [ "${LEGACY_GW_COUNT:-0}" -gt 0 ]; then
    pass "Found ${LEGACY_GW_COUNT} legacy Istio Gateway(s) (networking.istio.io) configured"
fi

section "Observability add-ons (optional)"
declare -a OBS_NAMESPACES=()
if oc get crd kialis.kiali.io >/dev/null 2>&1; then
    mapfile -t KIALI_ITEMS < <(oc get kialis.kiali.io -A -o json 2>/dev/null | jq -c '.items[]?')
    for item in "${KIALI_ITEMS[@]}"; do
        name=$(echo "$item" | jq -r '.metadata.name')
        ns=$(echo "$item" | jq -r '.metadata.namespace')
        successful=$(cond_status "$item" Successful)
        if [ "$successful" == "True" ]; then
            pass "Kiali '${ns}/${name}' is Successful"
        else
            warn "Kiali '${ns}/${name}' — Successful condition is '${successful:-missing}'"
            collect_describe kialis.kiali.io "$name" "$ns"
        fi
        check_condition "Kiali deployment (${ns}/${name})" deployment "$name" "$ns" Available
        OBS_NAMESPACES+=("$ns")
    done
else
    info "Kiali CRD not installed — skipping"
fi

if oc get crd ossmconsoles.kiali.io >/dev/null 2>&1; then
    mapfile -t OSSMC_ITEMS < <(oc get ossmconsoles.kiali.io -A -o json 2>/dev/null | jq -c '.items[]?')
    for item in "${OSSMC_ITEMS[@]}"; do
        name=$(echo "$item" | jq -r '.metadata.name')
        ns=$(echo "$item" | jq -r '.metadata.namespace')
        successful=$(cond_status "$item" Successful)
        if [ "$successful" == "True" ]; then
            pass "OSSMConsole '${ns}/${name}' is Successful"
        else
            warn "OSSMConsole '${ns}/${name}' — Successful condition is '${successful:-missing}'"
        fi
        OBS_NAMESPACES+=("$ns")
    done
else
    info "OSSMConsole CRD not installed — skipping (optional)"
fi

if oc get crd tempostacks.tempo.grafana.com >/dev/null 2>&1; then
    mapfile -t TEMPO_ITEMS < <(oc get tempostacks.tempo.grafana.com -A -o json 2>/dev/null | jq -c '.items[]?')
    for item in "${TEMPO_ITEMS[@]}"; do
        name=$(echo "$item" | jq -r '.metadata.name')
        ns=$(echo "$item" | jq -r '.metadata.namespace')
        ready=$(cond_status "$item" Ready)
        failed=$(cond_status "$item" Failed)
        pending=$(cond_status "$item" Pending)
        if [ "$ready" == "True" ]; then
            pass "Tempo '${ns}/${name}' is Ready"
        elif [ "$failed" == "True" ]; then
            fail "Tempo '${ns}/${name}' — Failed condition is True"
            collect_describe tempostacks.tempo.grafana.com "$name" "$ns"
        elif [ "$pending" == "True" ]; then
            warn "Tempo '${ns}/${name}' is still Pending (components still starting or waiting on dependencies)"
        else
            warn "Tempo '${ns}/${name}' — no Ready/Pending/Failed condition found"
            collect_describe tempostacks.tempo.grafana.com "$name" "$ns"
        fi
        OBS_NAMESPACES+=("$ns")
    done
else
    info "Tempo CRD not installed — skipping"
fi

if oc get crd opentelemetrycollectors.opentelemetry.io >/dev/null 2>&1; then
    mapfile -t OTEL_ITEMS < <(oc get opentelemetrycollectors.opentelemetry.io -A -o json 2>/dev/null | jq -c '.items[]?')
    for item in "${OTEL_ITEMS[@]}"; do
        name=$(echo "$item" | jq -r '.metadata.name')
        ns=$(echo "$item" | jq -r '.metadata.namespace')
        # The OpenTelemetry Operator names the generated Deployment "<cr-name>-collector".
        check_condition "OpenTelemetryCollector deployment (${ns}/${name})" deployment "${name}-collector" "$ns" Available
        OBS_NAMESPACES+=("$ns")
    done
else
    info "OpenTelemetryCollector CRD not installed — skipping"
fi

mapfile -t UNIQUE_OBS_NS < <(dedup_array "${OBS_NAMESPACES[@]}")
for ns in "${UNIQUE_OBS_NS[@]}"; do
    check_pods_ready "$ns"
done

section "Data plane proxy sync"
mapfile -t ISTIOD_PODS < <(for ns in "${UNIQUE_CONTROL_NS[@]}"; do oc get pod -n "$ns" -l app=istiod -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' 2>/dev/null; done)
if command -v istioctl >/dev/null 2>&1; then
    STATUS_OUT=$(istioctl proxy-status 2>&1)
    echo "$STATUS_OUT" > "${BUNDLE_DIR}/proxy-status.txt"
    # istioctl's table format varies by version; "STALE" is the one stable keyword
    # it prints for a proxy with an outdated/failed config push, across versions.
    if echo "$STATUS_OUT" | grep -qi 'stale'; then
        warn "Some proxies report STALE config — see ${BUNDLE_DIR}/proxy-status.txt"
    else
        pass "No stale proxies reported (istioctl proxy-status)"
    fi
else
    if [ ${#ISTIOD_PODS[@]} -eq 0 ]; then
        warn "istioctl not found and no istiod pods found — skipping proxy sync check"
    else
        TOTAL_STALE=0
        CHECKED=0
        for entry in "${ISTIOD_PODS[@]}"; do
            pod_ns=$(echo "$entry" | awk '{print $1}')
            pod_name=$(echo "$entry" | awk '{print $2}')
            SYNCZ=$(oc get --raw "/api/v1/namespaces/${pod_ns}/pods/${pod_name}:8080/proxy/debug/syncz" 2>&1)
            if ! echo "$SYNCZ" | jq -e . >/dev/null 2>&1; then
                warn "Could not reach debug endpoint on istiod pod ${pod_ns}/${pod_name} (install istioctl for a reliable proxy sync check)"
                continue
            fi
            echo "$SYNCZ" > "${BUNDLE_DIR}/syncz-${pod_ns}-${pod_name}.json"
            stale=$(echo "$SYNCZ" | jq -r '[.[] | select(.cluster_sent != .cluster_acked)] | length')
            TOTAL_STALE=$((TOTAL_STALE + stale))
            CHECKED=$((CHECKED + 1))
        done
        if [ "$CHECKED" -eq 0 ]; then
            warn "Could not reach any istiod debug endpoints — install istioctl for proxy sync checks"
        elif [ "$TOTAL_STALE" -eq 0 ]; then
            pass "All proxies synced with istiod across ${CHECKED} control-plane pod(s) checked (via /debug/syncz, no istioctl installed)"
        else
            warn "${TOTAL_STALE} proxy(ies) have stale config — see ${BUNDLE_DIR}/syncz-*.json"
        fi
    fi
fi

section "Config analysis"
if command -v istioctl >/dev/null 2>&1; then
    ANALYZE_OUT=$(istioctl analyze -A 2>&1)
    ANALYZE_RC=$?
    echo "$ANALYZE_OUT" > "${BUNDLE_DIR}/istioctl-analyze.txt"
    if [ "$ANALYZE_RC" -eq 0 ]; then
        pass "istioctl analyze found no issues"
    else
        warn "istioctl analyze reported issues — see ${BUNDLE_DIR}/istioctl-analyze.txt"
    fi
else
    DOWNLOAD_RES=$(oc get consoleclidownload -o name 2>/dev/null | grep -i istioctl | head -1)
    if [ -n "$DOWNLOAD_RES" ]; then
        HREF=$(oc get "$DOWNLOAD_RES" -o json 2>/dev/null | jq -r '.spec.links[0].href // empty')
        warn "istioctl not found locally — skipping config analysis. Download it from: ${HREF:-<see oc get $DOWNLOAD_RES>}"
    else
        warn "istioctl not found locally — skipping config analysis. Check the OpenShift console's 'Command line tools' page for an istioctl download (OSSM 3.5+), or the Red Hat OSSM documentation."
    fi
fi

section "Summary"
echo -e "${BGreen}${PASS_COUNT} passed${NC}, ${BYellow}${WARN_COUNT} warnings${NC}, ${BRed}${FAIL_COUNT} failed${NC}"
{
    echo ""
    echo "${PASS_COUNT} passed, ${WARN_COUNT} warnings, ${FAIL_COUNT} failed"
} >> "$REPORT_FILE"

BUNDLE_TARBALL="./doctor-reports/doctor-bundle-${TIMESTAMP}.tar.gz"
tar -czf "$BUNDLE_TARBALL" -C "$OUT_DIR" .
echo "Full report and support bundle saved to: ${BUNDLE_TARBALL}"

if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
fi
exit 0
