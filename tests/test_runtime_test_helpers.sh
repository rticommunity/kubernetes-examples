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

cat > "$tmp_dir/participant.xml" <<'XML'
<element>udpv4_wan://203.0.113.20:7400</element>
XML
render_external_participant "$tmp_dir/participant.xml" "$tmp_dir/rendered/participant.xml" "nlb.example.test" "7400"
grep -Fx '<element>udpv4_wan://nlb.example.test:7400</element>' "$tmp_dir/rendered/participant.xml"

subscriber_log_has_data $'starting\nReceived sample\n'
if subscriber_log_has_data $'starting\nno data\n'; then
    echo "subscriber_log_has_data accepted a log without data" >&2
    exit 1
fi
