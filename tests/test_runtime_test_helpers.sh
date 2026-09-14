#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/tests/lib/runtime_test_helpers.sh"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
export RTI_TEST_NAMESPACE="rti-test-unit"
export RTI_TEST_RENDER_DIR="$tmp_dir/rendered"

cat > "$tmp_dir/service.yaml" <<'YAML'
apiVersion: v1
kind: Service
metadata:
  name: rs-rwt-0
  namespace: rti-examples
spec:
  type: NodePort
  ports:
    - protocol: UDP
      port: 7400
YAML

render_manifest "$tmp_dir/service.yaml" "$tmp_dir/rendered/service.yaml" "30395"
grep -Fx '  namespace: rti-test-unit' "$tmp_dir/rendered/service.yaml"
grep -Fx '      nodePort: 30395' "$tmp_dir/rendered/service.yaml"

cat > "$tmp_dir/no-namespace.yaml" <<'YAML'
apiVersion: v1
kind: Service
metadata:
  name: no-namespace
YAML
if render_manifest "$tmp_dir/no-namespace.yaml" "$tmp_dir/rendered/no-namespace.yaml"; then
    echo "render_manifest accepted a manifest without the source namespace" >&2
    exit 1
fi

cat > "$tmp_dir/participant.xml" <<'XML'
<element>udpv4_wan://203.0.113.20:7400</element>
XML
render_external_participant "$tmp_dir/participant.xml" "$tmp_dir/rendered/participant.xml" "nlb.example.test" "7400"
grep -Fx '<element>udpv4_wan://nlb.example.test:7400</element>' "$tmp_dir/rendered/participant.xml"

render_external_participant \
    "$REPO_ROOT/external_to_pod_gw/rwt_participant.xml" \
    "$tmp_dir/rendered/nodeport.xml" \
    "127.0.0.1" \
    "30395"
grep -Fq 'udpv4_wan://127.0.0.1:30395' "$tmp_dir/rendered/nodeport.xml"
grep -Fq '<qos_library name="RWT_Demo">' "$tmp_dir/rendered/nodeport.xml"
grep -Fq '<qos_profile name="RWT_Profile">' "$tmp_dir/rendered/nodeport.xml"
grep -Fq '<mask>UDPv4_WAN</mask>' "$tmp_dir/rendered/nodeport.xml"

render_external_participant \
    "$REPO_ROOT/external_to_pod_lb_gw/rwt_participant.xml" \
    "$tmp_dir/rendered/loadbalancer.xml" \
    "nlb.example.test" \
    "7400"
grep -Fq 'udpv4_wan://nlb.example.test:7400' "$tmp_dir/rendered/loadbalancer.xml"
grep -Fq '<qos_library name="RWT_Demo">' "$tmp_dir/rendered/loadbalancer.xml"
grep -Fq '<qos_profile name="RWT_Profile">' "$tmp_dir/rendered/loadbalancer.xml"
grep -Fq '<mask>UDPv4_WAN</mask>' "$tmp_dir/rendered/loadbalancer.xml"

cat > "$tmp_dir/no-peer.xml" <<'XML'
<element>udpv4_lan://127.0.0.1:7400</element>
XML
if render_external_participant "$tmp_dir/no-peer.xml" "$tmp_dir/rendered/no-peer.xml" "nlb.example.test" "7400"; then
    echo "render_external_participant accepted XML without a WAN peer" >&2
    exit 1
fi

gateway_test_bin="$tmp_dir/gateway-bin"
gateway_trace="$tmp_dir/gateway-trace.txt"
gateway_results="$tmp_dir/gateway-results"
gateway_render_dir="$gateway_results/rendered"
mkdir -p "$gateway_test_bin"
touch "$gateway_trace"
printf 'test-license\n' > "$tmp_dir/rti_license.dat"

cat > "$gateway_test_bin/kubectl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail

case "$1" in
    apply)
        printf 'apply:%s\n' "$3" >> "$FAKE_GATEWAY_TRACE"
        ;;
    rollout)
        printf 'rollout:%s\n' "$3" >> "$FAKE_GATEWAY_TRACE"
        ;;
    create)
        if [[ "$2" == "namespace" ]]; then
            printf 'namespace:%s\n' "$3" >> "$FAKE_GATEWAY_TRACE"
        elif [[ "$2" == "configmap" ]]; then
            printf 'configmap:%s:%s\n' "$3" "$4" >> "$FAKE_GATEWAY_TRACE"
        fi
        ;;
    set)
        manifest=""
        public_ip=""
        shift
        while [[ "$#" -gt 0 ]]; do
            if [[ "$1" == "-f" ]]; then
                manifest="$2"
                shift 2
                continue
            fi
            if [[ "$1" == PUBLIC_IP=* ]]; then
                public_ip="${1#PUBLIC_IP=}"
            fi
            shift
        done
        printf 'set-public-ip:%s\n' "$public_ip" >> "$FAKE_GATEWAY_TRACE"
        sed "s/203\.0\.113\.20/$public_ip/" "$manifest"
        ;;
    get)
        if [[ "$2" == "service" ]]; then
            printf 'load-balancer-hostname\n' >> "$FAKE_GATEWAY_TRACE"
            printf 'nlb.example.test'
        elif [[ "$2" == "pods" ]]; then
            printf 'subscriber-pod'
        fi
        ;;
    logs)
        printf 'Received sample\n'
        ;;
esac
SH
chmod +x "$gateway_test_bin/kubectl"

cat > "$gateway_test_bin/docker" <<'SH'
#!/usr/bin/env bash
set -euo pipefail

printf 'docker:%s\n' "$*" >> "$FAKE_GATEWAY_TRACE"
SH
chmod +x "$gateway_test_bin/docker"

if ! env -u RTI_EXTERNAL_ADDRESS \
    PATH="$gateway_test_bin:$PATH" \
    FAKE_GATEWAY_TRACE="$gateway_trace" \
    RTI_LICENSE_FILE="$tmp_dir/rti_license.dat" \
    RTI_TEST_RESULTS_DIR="$gateway_results" \
    RTI_TEST_RENDER_DIR="$gateway_render_dir" \
    GITHUB_RUN_ID="12345" \
    GITHUB_RUN_ATTEMPT="2" \
    bash "$REPO_ROOT/tests/run_external_gateway_test.sh" loadbalancer; then
    echo "loadbalancer mode must discover its endpoint without RTI_EXTERNAL_ADDRESS" >&2
    exit 1
fi

grep -Fx 'namespace:rti-test-loadbalancer-12345-2' "$gateway_trace"

rendered_gateway_dir="$gateway_render_dir/loadbalancer"
cmp "$REPO_ROOT/external_to_pod_lb_gw/USER_ROUTING_SERVICE.xml" \
    "$rendered_gateway_dir/USER_ROUTING_SERVICE.xml"
grep -Fq 'udpv4_wan://nlb.example.test:7400' "$rendered_gateway_dir/rwt_participant.xml"
grep -Fq 'value: "nlb.example.test"' "$rendered_gateway_dir/rtiroutingservice.yaml"
grep -Fq "configmap:routingservice-rwt:--from-file=USER_ROUTING_SERVICE.xml=$rendered_gateway_dir/USER_ROUTING_SERVICE.xml" \
    "$gateway_trace"

service_apply_line="$(grep -nF "apply:$rendered_gateway_dir/rtiroutingservice_loadbalancer.yaml" "$gateway_trace" | cut -d: -f1)"
hostname_line="$(grep -nF 'load-balancer-hostname' "$gateway_trace" | cut -d: -f1)"
public_ip_line="$(grep -nF 'set-public-ip:nlb.example.test' "$gateway_trace" | cut -d: -f1)"
routing_configmap_line="$(grep -nF 'configmap:routingservice-rwt:' "$gateway_trace" | cut -d: -f1)"

if [[ -z "$service_apply_line" || -z "$hostname_line" || -z "$public_ip_line" || -z "$routing_configmap_line" ]] ||
    (( service_apply_line >= hostname_line || hostname_line >= public_ip_line || public_ip_line >= routing_configmap_line )); then
    echo "loadbalancer mode did not apply, discover, and render in endpoint dependency order" >&2
    exit 1
fi

for accepted_log in \
    $'starting\nReceived sample\n' \
    $'starting\nsamples received\n' \
    $'starting\nSamples received\n' \
    $'starting\nLatency: 1 ms\n' \
    $'starting\nissue received\n'
do
    if ! subscriber_log_has_data "$accepted_log"; then
        echo "subscriber_log_has_data rejected a supported data log" >&2
        exit 1
    fi
done

if subscriber_log_has_data $'starting\nno data\n'; then
    echo "subscriber_log_has_data accepted a log without data" >&2
    exit 1
fi

unset RTI_LICENSE_FILE
if require_runtime_prerequisites; then
    echo "require_runtime_prerequisites accepted an unset RTI_LICENSE_FILE" >&2
    exit 1
fi

grep -Fq 'pull_request:' "$REPO_ROOT/.github/workflows/ci.yml"
if grep -Fq 'integration-tests:' "$REPO_ROOT/.github/workflows/ci.yml"; then
    echo "static CI must not retain the runtime integration job" >&2
    exit 1
fi
grep -Fq 'refs/heads/main' "$REPO_ROOT/.github/workflows/runtime-tests.yml"
grep -Fq 'id-token: write' "$REPO_ROOT/.github/workflows/runtime-tests.yml"
grep -Fq 'aws-actions/configure-aws-credentials' "$REPO_ROOT/.github/workflows/runtime-tests.yml"
test -f "$REPO_ROOT/docs/aws-nlb-runtime-testing.md"
grep -Fq 'id-token: write' "$REPO_ROOT/docs/aws-nlb-runtime-testing.md"
grep -Fq 'RTI_LICENSE' "$REPO_ROOT/docs/aws-nlb-runtime-testing.md"
grep -Fq 'rti-test-' "$REPO_ROOT/docs/aws-nlb-runtime-testing.md"
