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
