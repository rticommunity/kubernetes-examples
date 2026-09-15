#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REPO_ROOT/tests/lib/runtime_test_helpers.sh"

tmp_dir="$REPO_ROOT/tests/results/runtime-test-helper-test-$$"
mkdir -p "$tmp_dir"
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

printf 'kubectl:%s\n' "$*" >> "$FAKE_GATEWAY_TRACE"
if [[ "${1:-}" == "--context" ]]; then
    shift 2
fi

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
            printf 'subscriber-log-poll\n' >> "$FAKE_GATEWAY_TRACE"
            printf 'subscriber-pod'
        fi
        ;;
    logs)
        printf 'subscriber-log-read\n' >> "$FAKE_GATEWAY_TRACE"
        log_reads=0
        if [[ -f "$FAKE_GATEWAY_LOG_CALLS" ]]; then
            log_reads="$(cat "$FAKE_GATEWAY_LOG_CALLS")"
        fi
        log_reads=$(( log_reads + 1 ))
        printf '%s\n' "$log_reads" > "$FAKE_GATEWAY_LOG_CALLS"
        if [[ "$log_reads" -le "${FAKE_GATEWAY_LOGS_BEFORE_DATA:-0}" ]]; then
            printf 'starting\n'
        else
            printf 'Received sample\n'
        fi
        ;;
    delete)
        if [[ "$2" == "namespace" ]]; then
            printf 'delete-namespace:%s\n' "$3" >> "$FAKE_GATEWAY_TRACE"
            if [[ "${FAKE_DELETE_NAMESPACE_FAIL:-0}" == "1" ]]; then
                printf 'namespace deletion failed\n' >&2
                exit 1
            fi
        fi
        ;;
esac
SH
chmod +x "$gateway_test_bin/kubectl"

cat > "$gateway_test_bin/docker" <<'SH'
#!/usr/bin/env bash
set -euo pipefail

case "$1" in
    run)
        printf 'docker-start:%s\n' "$*" >> "$FAKE_GATEWAY_TRACE"
        if [[ "${FAKE_DOCKER_START_FAILURE:-0}" == "1" ]]; then
            exit 1
        fi
        printf '%s\n' "$$" > "$FAKE_GATEWAY_DOCKER_PID"
        printf 'fake publisher stdout\n'
        printf 'fake publisher stderr\n' >&2
        if [[ "${FAKE_DOCKER_EXIT_AFTER_START_FAILURE:-0}" == "1" ]]; then
            sleep 2
            exit 1
        fi
        trap 'printf "docker-stopped:143\n" >> "$FAKE_GATEWAY_TRACE"; exit 143' TERM INT
        while true; do
            sleep 1
        done
        ;;
    stop)
        printf 'docker-stop:%s\n' "$2" >> "$FAKE_GATEWAY_TRACE"
        if [[ "${FAKE_DOCKER_STOP_FAILURE:-0}" == "1" ]]; then
            exit 1
        fi
        kill -TERM "$(cat "$FAKE_GATEWAY_DOCKER_PID")"
        ;;
    kill)
        printf 'docker-kill:%s\n' "$2" >> "$FAKE_GATEWAY_TRACE"
        kill -TERM "$(cat "$FAKE_GATEWAY_DOCKER_PID")"
        ;;
esac
SH
chmod +x "$gateway_test_bin/docker"

run_gateway_test() {
    local mode="$1"
    shift

    env -u RTI_EXTERNAL_ADDRESS \
        PATH="$gateway_test_bin:$PATH" \
        FAKE_GATEWAY_TRACE="$gateway_trace" \
        FAKE_GATEWAY_DOCKER_PID="$tmp_dir/gateway-docker.pid" \
        FAKE_GATEWAY_LOG_CALLS="$tmp_dir/gateway-log-calls" \
        RTI_LICENSE_FILE="$tmp_dir/rti_license.dat" \
        RTI_TEST_RESULTS_DIR="$gateway_results" \
        RTI_TEST_RENDER_DIR="$gateway_render_dir" \
        GITHUB_RUN_ID="12345" \
        GITHUB_RUN_ATTEMPT="2" \
        "$@" \
        bash "$REPO_ROOT/tests/run_external_gateway_test.sh" "$mode"
}

gateway_regression_failed=0
direct_runner_regression_failed=0
if ! run_gateway_test loadbalancer FAKE_GATEWAY_LOGS_BEFORE_DATA=1; then
    echo "loadbalancer mode must discover its endpoint without RTI_EXTERNAL_ADDRESS" >&2
    gateway_regression_failed=1
fi

grep -Fx 'namespace:rti-test-loadbalancer-12345-2' "$gateway_trace"

rendered_gateway_dir="$gateway_render_dir/loadbalancer"
cmp "$REPO_ROOT/external_to_pod_lb_gw/USER_ROUTING_SERVICE.xml" \
    "$rendered_gateway_dir/USER_ROUTING_SERVICE.xml"
grep -Fq 'udpv4_wan://nlb.example.test:7400' "$rendered_gateway_dir/rwt_participant.xml"
grep -Fq 'value: "nlb.example.test"' "$rendered_gateway_dir/rtiroutingservice.yaml"
grep -Fq "configmap:routingservice-rwt:--from-file=USER_ROUTING_SERVICE.xml=$rendered_gateway_dir/USER_ROUTING_SERVICE.xml" \
    "$gateway_trace"
grep -Fq "docker-start:run --rm --name rti-dds-ping-12345-2 --network host -v $rendered_gateway_dir/rwt_participant.xml:/config/rwt_participant.xml:ro -v $tmp_dir/rti_license.dat:/opt/rti.com/rti_connext_dds-7.7.0/rti_license.dat:ro rticom/dds-ping:7.7.0 -qosFile /config/rwt_participant.xml -qosProfile RWT_Demo::RWT_Profile -publisher -domainId 100" \
    "$gateway_trace"
grep -Fx 'subscriber-log-read' "$gateway_trace"
if [[ "$(grep -c '^subscriber-log-read$' "$gateway_trace")" -lt 2 ]]; then
    echo "gateway runner did not poll subscriber logs before data arrived" >&2
    exit 1
fi
grep -Fx 'docker-stop:rti-dds-ping-12345-2' "$gateway_trace"
grep -Fx 'docker-stopped:143' "$gateway_trace"
if kill -0 "$(cat "$tmp_dir/gateway-docker.pid")" 2>/dev/null; then
    echo "gateway runner did not reap the external publisher" >&2
    exit 1
fi
test -f "$gateway_results/loadbalancer/external-publisher.log"
grep -Fx 'fake publisher stdout' "$gateway_results/loadbalancer/external-publisher.log"
grep -Fx 'fake publisher stderr' "$gateway_results/loadbalancer/external-publisher.log"

service_apply_line="$(grep -nF "apply:$rendered_gateway_dir/rtiroutingservice_loadbalancer.yaml" "$gateway_trace" | head -1 | cut -d: -f1)"
hostname_line="$(grep -nF 'load-balancer-hostname' "$gateway_trace" | head -1 | cut -d: -f1)"
public_ip_line="$(grep -nF 'set-public-ip:nlb.example.test' "$gateway_trace" | head -1 | cut -d: -f1)"
routing_configmap_line="$(grep -nF 'configmap:routingservice-rwt:' "$gateway_trace" | head -1 | cut -d: -f1)"

if [[ -z "$service_apply_line" || -z "$hostname_line" || -z "$public_ip_line" || -z "$routing_configmap_line" ]] ||
    (( service_apply_line >= hostname_line || hostname_line >= public_ip_line || public_ip_line >= routing_configmap_line )); then
    echo "loadbalancer mode did not apply, discover, and render in endpoint dependency order" >&2
    exit 1
fi

: > "$gateway_trace"
if run_gateway_test loadbalancer FAKE_DOCKER_START_FAILURE=1; then
    echo "gateway runner accepted a publisher startup failure" >&2
    exit 1
fi

: > "$gateway_trace"
rm -f "$tmp_dir/gateway-log-calls"
early_publisher_output="$tmp_dir/early-publisher-output.txt"
if run_gateway_test loadbalancer FAKE_DOCKER_EXIT_AFTER_START_FAILURE=1 FAKE_GATEWAY_LOGS_BEFORE_DATA=1 \
    > "$early_publisher_output" 2>&1; then
    echo "gateway runner accepted an early publisher failure" >&2
    exit 1
fi
grep -Fq '[ERROR] External publisher exited with a nonzero status' "$early_publisher_output"
if grep -Fq 'docker-stop:' "$gateway_trace"; then
    echo "gateway runner attempted to stop an already exited publisher" >&2
    exit 1
fi

: > "$gateway_trace"
stop_failure_output="$tmp_dir/stop-failure-output.txt"
if run_gateway_test loadbalancer FAKE_DOCKER_STOP_FAILURE=1 > "$stop_failure_output" 2>&1; then
    echo "gateway runner accepted a failed publisher stop" >&2
    exit 1
fi
grep -Fq '[ERROR] Failed to stop external publisher container: rti-dds-ping-12345-2' \
    "$stop_failure_output"
grep -Fx 'docker-stop:rti-dds-ping-12345-2' "$gateway_trace"
grep -Fx 'docker-kill:rti-dds-ping-12345-2' "$gateway_trace"
grep -Fx 'docker-stopped:143' "$gateway_trace"
if kill -0 "$(cat "$tmp_dir/gateway-docker.pid")" 2>/dev/null; then
    echo "gateway runner did not terminate and reap the publisher after docker stop failed" >&2
    exit 1
fi

: > "$gateway_trace"
if run_gateway_test loadbalancer FAKE_DELETE_NAMESPACE_FAIL=1; then
    echo "gateway runner accepted a namespace deletion failure after successful work" >&2
    exit 1
fi
grep -Fx 'delete-namespace:rti-test-loadbalancer-12345-2' "$gateway_trace"

: > "$gateway_trace"
if run_gateway_test loadbalancer FAKE_DOCKER_START_FAILURE=1 FAKE_DELETE_NAMESPACE_FAIL=1; then
    echo "gateway runner accepted a test failure when namespace cleanup also failed" >&2
    exit 1
fi
grep -Fx 'delete-namespace:rti-test-loadbalancer-12345-2' "$gateway_trace"

integration_test_bin="$tmp_dir/integration-bin"
integration_trace="$tmp_dir/integration-trace.txt"
integration_results="$tmp_dir/integration-results"
integration_render_dir="$integration_results/rendered"
mkdir -p "$integration_test_bin"
touch "$integration_trace"

cat > "$integration_test_bin/kubectl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail

printf 'kubectl:%s\n' "$*" >> "$FAKE_INTEGRATION_TRACE"
if [[ "${1:-}" == "--context" ]]; then
    shift 2
fi

case "$1" in
    apply)
        printf 'apply:%s\n' "$3" >> "$FAKE_INTEGRATION_TRACE"
        if [[ "${FAKE_APPLY_FAIL:-0}" == "1" ]]; then
            printf 'application failed\n' >&2
            exit 1
        fi
        ;;
    rollout)
        printf 'rollout:%s\n' "$3" >> "$FAKE_INTEGRATION_TRACE"
        ;;
    create)
        printf 'create:%s\n' "$2" >> "$FAKE_INTEGRATION_TRACE"
        ;;
    get)
        if [[ "$2" == "pods" ]]; then
            printf 'subscriber-pod'
        fi
        ;;
    logs)
        printf 'subscriber-log-read\n' >> "$FAKE_INTEGRATION_TRACE"
        printf 'Received sample\n'
        ;;
    delete)
        if [[ "$2" == "namespace" ]]; then
            printf 'delete-namespace:%s\n' "$3" >> "$FAKE_INTEGRATION_TRACE"
            if [[ "${FAKE_DELETE_NAMESPACE_FAIL:-0}" == "1" ]]; then
                printf 'namespace deletion failed\n' >&2
                exit 1
            fi
        fi
        ;;
esac
SH
chmod +x "$integration_test_bin/kubectl"

run_integration_test() {
    env PATH="$integration_test_bin:$PATH" \
        FAKE_INTEGRATION_TRACE="$integration_trace" \
        RTI_LICENSE_FILE="$tmp_dir/rti_license.dat" \
        RTI_TEST_RESULTS_DIR="$integration_results" \
        RTI_TEST_RENDER_DIR="$integration_render_dir" \
        GITHUB_RUN_ID="67890" \
        GITHUB_RUN_ATTEMPT="3" \
        "$@" \
        bash "$REPO_ROOT/tests/run_integration_tests.sh" kind intra_pod_shmem
}

integration_output="$tmp_dir/integration-output.txt"
if ! run_integration_test > "$integration_output" 2>&1; then
    cat "$integration_output" >&2
    echo "integration runner must complete the supported shared-memory case" >&2
    exit 1
fi
if grep -Fq "awk: can't open file" "$integration_output"; then
    cat "$integration_output" >&2
    echo "integration runner must not pass unmatched manifest globs to awk" >&2
    exit 1
fi

: > "$gateway_trace"
if ! run_gateway_test nodeport KUBECTL_CONTEXT=prod; then
    echo "nodeport mode must complete with a malicious inherited context" >&2
    direct_runner_regression_failed=1
fi
for expected_gateway_call in \
    'kubectl:--context kind-rti-test create namespace rti-test-nodeport-12345-2' \
    "kubectl:--context kind-rti-test apply -f $gateway_render_dir/nodeport/rticlouddiscoveryservice.yaml" \
    'kubectl:--context kind-rti-test delete namespace rti-test-nodeport-12345-2 --ignore-not-found=true --timeout=60s'
do
    if ! grep -Fxq "$expected_gateway_call" "$gateway_trace"; then
        echo "nodeport runner did not force kind-rti-test: $expected_gateway_call" >&2
        direct_runner_regression_failed=1
    fi
done
if grep -Fq 'kubectl:--context prod ' "$gateway_trace"; then
    echo "nodeport runner honored the malicious prod context" >&2
    direct_runner_regression_failed=1
fi

: > "$gateway_trace"
if ! run_gateway_test loadbalancer KUBECTL_CONTEXT=eks-runtime; then
    echo "loadbalancer mode must complete with its configured EKS context" >&2
    direct_runner_regression_failed=1
fi
if ! grep -Fxq 'kubectl:--context eks-runtime create namespace rti-test-loadbalancer-12345-2' \
    "$gateway_trace"; then
    echo "loadbalancer runner did not retain its configured EKS context" >&2
    direct_runner_regression_failed=1
fi
if grep -Fq 'kubectl:--context kind-rti-test ' "$gateway_trace"; then
    echo "loadbalancer runner forced the Kind context" >&2
    direct_runner_regression_failed=1
fi

: > "$integration_trace"
if ! run_integration_test KUBECTL_CONTEXT=prod > "$integration_output" 2>&1; then
    cat "$integration_output" >&2
    echo "integration runner must complete with a malicious inherited context" >&2
    direct_runner_regression_failed=1
fi
for expected_integration_call in \
    'kubectl:--context kind-rti-test create namespace rti-test-67890-3' \
    "kubectl:--context kind-rti-test apply -f $integration_render_dir/intra_pod_shmem/rticlouddiscoveryservice.yaml" \
    'kubectl:--context kind-rti-test delete namespace rti-test-67890-3 --ignore-not-found=true --timeout=60s'
do
    if ! grep -Fxq "$expected_integration_call" "$integration_trace"; then
        echo "integration runner did not force kind-rti-test: $expected_integration_call" >&2
        direct_runner_regression_failed=1
    fi
done
if grep -Fq 'kubectl:--context prod ' "$integration_trace"; then
    echo "integration runner honored the malicious prod context" >&2
    direct_runner_regression_failed=1
fi

if run_integration_test FAKE_DELETE_NAMESPACE_FAIL=1; then
    echo "integration runner accepted a namespace deletion failure after successful work" >&2
    exit 1
fi
grep -Fx 'delete-namespace:rti-test-67890-3' "$integration_trace"

: > "$integration_trace"
if run_integration_test FAKE_APPLY_FAIL=1 FAKE_DELETE_NAMESPACE_FAIL=1; then
    echo "integration runner accepted a test failure when namespace cleanup also failed" >&2
    exit 1
fi
grep -Fx 'delete-namespace:rti-test-67890-3' "$integration_trace"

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
ci_workflow_regression_failed=0
documentation_regression_failed=0
if ! grep -Fq 'make test-runtime-helpers' "$REPO_ROOT/.github/workflows/ci.yml"; then
    echo "static CI must invoke the no-cluster runtime helper regression" >&2
    ci_workflow_regression_failed=1
fi
if ! grep -Fq '! -path "./tests/kind-config.yaml"' "$REPO_ROOT/.github/workflows/ci.yml"; then
    echo "static CI must exclude the Kind configuration from Kubernetes API validation" >&2
    ci_workflow_regression_failed=1
fi
if ! grep -Fq '! -path "./.yamllint.yml"' "$REPO_ROOT/.github/workflows/ci.yml"; then
    echo "static CI must exclude the yamllint configuration from Kubernetes API validation" >&2
    ci_workflow_regression_failed=1
fi
if ! grep -Fq '`ValidatingAdmissionPolicy` does not constrain read verbs' \
    "$REPO_ROOT/docs/aws-nlb-runtime-testing.md"; then
    echo "AWS NLB documentation must state that the admission policy does not restrict reads" >&2
    documentation_regression_failed=1
fi
if ! grep -Fq '`get`, `list`, and `watch` remain broad if RBAC grants them, including Pod logs' \
    "$REPO_ROOT/docs/aws-nlb-runtime-testing.md"; then
    echo "AWS NLB documentation must describe broad get/list/watch and Pod log access" >&2
    documentation_regression_failed=1
fi
if (( ci_workflow_regression_failed || gateway_regression_failed || direct_runner_regression_failed || documentation_regression_failed )); then
    exit 1
fi
grep -Fq 'security-events: write' "$REPO_ROOT/.github/workflows/ci.yml"
grep -Fq 'refs/heads/main' "$REPO_ROOT/.github/workflows/runtime-tests.yml"
grep -Fq 'id-token: write' "$REPO_ROOT/.github/workflows/runtime-tests.yml"
grep -Fq 'aws-actions/configure-aws-credentials' "$REPO_ROOT/.github/workflows/runtime-tests.yml"
kind_action_configuration="$(awk '
    /^      - id: setup-kind$/ { capture = 1 }
    capture && /^      - / && $0 != "      - id: setup-kind" { exit }
    capture { print }
' "$REPO_ROOT/.github/workflows/runtime-tests.yml")"
expected_kind_action_configuration=$'      - id: setup-kind\n        uses: helm/kind-action@v1\n        with:\n          node_image: kindest/node:v1.35.8\n          config: tests/kind-config.yaml\n          cluster_name: rti-test'
if [[ "$kind_action_configuration" != "$expected_kind_action_configuration" ]]; then
    echo "Kind action must configure the rti-test cluster with the pinned node image and config" >&2
    exit 1
fi
grep -Fq -- '- name: Run Kind integration examples' "$REPO_ROOT/.github/workflows/runtime-tests.yml"
grep -A 5 -F -- '- name: Run Kind integration examples' \
    "$REPO_ROOT/.github/workflows/runtime-tests.yml" | grep -Fq 'KUBECTL_CONTEXT=kind-rti-test'
grep -A 2 -F -- '- name: Run Kind NodePort gateway' \
    "$REPO_ROOT/.github/workflows/runtime-tests.yml" |
    grep -Fx '        if: always()'
grep -A 5 -F -- '- name: Run Kind NodePort gateway' \
    "$REPO_ROOT/.github/workflows/runtime-tests.yml" | grep -Fq 'KUBECTL_CONTEXT=kind-rti-test'
test -f "$REPO_ROOT/docs/aws-nlb-runtime-testing.md"
grep -Fq 'id-token: write' "$REPO_ROOT/docs/aws-nlb-runtime-testing.md"
grep -Fq 'RTI_LICENSE' "$REPO_ROOT/docs/aws-nlb-runtime-testing.md"
grep -Fq 'rti-test-' "$REPO_ROOT/docs/aws-nlb-runtime-testing.md"
grep -Fq 'ValidatingAdmissionPolicyBinding' "$REPO_ROOT/docs/aws-nlb-runtime-testing.md"
grep -Fq 'Kubernetes RBAC cannot prefix-restrict namespace names' \
    "$REPO_ROOT/docs/aws-nlb-runtime-testing.md"
if grep -Fq 'authorization webhook' "$REPO_ROOT/docs/aws-nlb-runtime-testing.md"; then
    echo "AWS NLB documentation must specify the admission policy rather than an unspecified webhook" >&2
    exit 1
fi
grep -Fq 'RTI_LICENSE_FILE=/path/to/rti_license.dat make test-kind-runtime' "$REPO_ROOT/README.md"
if grep -Fq 'RTI_LICENSE_FILE=/path/to/rti_license.dat ./tests/run_external_gateway_test.sh nodeport' \
    "$REPO_ROOT/README.md"; then
    echo "README must not provide an unpinned standalone NodePort command" >&2
    exit 1
fi

make -n test > "$tmp_dir/make-test.txt"
grep -Fq './tests/run_integration_tests.sh kind pod_to_pod_unicast_disc pod_to_pod_multicast_disc intra_pod_shmem' \
    "$tmp_dir/make-test.txt"
grep -Fq './tests/run_external_gateway_test.sh nodeport' "$tmp_dir/make-test.txt"
make -n test-kind-runtime > "$tmp_dir/make-test-kind-runtime.txt"
grep -Fq './tests/run_external_gateway_test.sh nodeport' "$tmp_dir/make-test-kind-runtime.txt"
make -n test-advanced > "$tmp_dir/make-test-advanced.txt"
grep -Fq './tests/run_integration_tests.sh kind intra_pod_shmem' "$tmp_dir/make-test-advanced.txt"
grep -Fq './tests/run_external_gateway_test.sh nodeport' "$tmp_dir/make-test-advanced.txt"
make -n kind-test > "$tmp_dir/make-kind-test.txt"
grep -Fq 'kind delete cluster --name "rti-test"' "$tmp_dir/make-kind-test.txt"
make -n test-single CASE=pod_to_pod_unicast_disc > "$tmp_dir/make-test-single.txt"
grep -Fq './tests/run_integration_tests.sh kind "pod_to_pod_unicast_disc"' \
    "$tmp_dir/make-test-single.txt"

make -n kind-create > "$tmp_dir/make-kind-create.txt"
if grep -Fq 'kind create cluster --name rti-test --config tests/kind-config.yaml || true' \
    "$tmp_dir/make-kind-create.txt"; then
    echo "kind-create must not suppress cluster creation failures" >&2
    exit 1
fi
grep -Fq 'kind get clusters' "$tmp_dir/make-kind-create.txt"
grep -Fq 'kubectl --context "kind-rti-test" cluster-info' "$tmp_dir/make-kind-create.txt"

for make_output in \
    "$tmp_dir/make-test.txt" \
    "$tmp_dir/make-test-kind-runtime.txt" \
    "$tmp_dir/make-test-advanced.txt" \
    "$tmp_dir/make-test-single.txt" \
    "$tmp_dir/make-kind-test.txt"
do
    if ! grep -Fq 'KUBECTL_CONTEXT="kind-rti-test"' "$make_output"; then
        echo "Kind runtime target did not pass the expected kubectl context: $make_output" >&2
        exit 1
    fi
done

malicious_kind_cluster="unrelated-cluster"
malicious_kind_context="prod"
make -n KIND_CLUSTER="$malicious_kind_cluster" KIND_CONTEXT="$malicious_kind_context" test \
    > "$tmp_dir/make-malicious-test.txt"
make -n KIND_CLUSTER="$malicious_kind_cluster" KIND_CONTEXT="$malicious_kind_context" test-kind-runtime \
    > "$tmp_dir/make-malicious-test-kind-runtime.txt"
make -n KIND_CLUSTER="$malicious_kind_cluster" KIND_CONTEXT="$malicious_kind_context" test-advanced \
    > "$tmp_dir/make-malicious-test-advanced.txt"
make -n KIND_CLUSTER="$malicious_kind_cluster" KIND_CONTEXT="$malicious_kind_context" kind-test \
    > "$tmp_dir/make-malicious-kind-test.txt"
make -n KIND_CLUSTER="$malicious_kind_cluster" KIND_CONTEXT="$malicious_kind_context" \
    test-single CASE=pod_to_pod_unicast_disc > "$tmp_dir/make-malicious-test-single.txt"
make -n KIND_CLUSTER="$malicious_kind_cluster" KIND_CONTEXT="$malicious_kind_context" kind-create \
    > "$tmp_dir/make-malicious-kind-create.txt"

grep -Fq 'kind create cluster --name "rti-test" --config tests/kind-config.yaml' \
    "$tmp_dir/make-malicious-kind-create.txt"
grep -Fq 'grep -Fxq "rti-test"' "$tmp_dir/make-malicious-kind-create.txt"
grep -Fq 'kubectl --context "kind-rti-test" cluster-info' "$tmp_dir/make-malicious-kind-create.txt"

for make_output in \
    "$tmp_dir/make-malicious-test.txt" \
    "$tmp_dir/make-malicious-test-kind-runtime.txt" \
    "$tmp_dir/make-malicious-test-advanced.txt" \
    "$tmp_dir/make-malicious-test-single.txt" \
    "$tmp_dir/make-malicious-kind-test.txt"
do
    if grep -Fq "$malicious_kind_cluster" "$make_output" ||
        grep -Fq "$malicious_kind_context" "$make_output"; then
        echo "Kind target honored a prod context override: $make_output" >&2
        exit 1
    fi
    if grep -F 'KUBECTL_CONTEXT=' "$make_output" |
        grep -Fv 'KUBECTL_CONTEXT="kind-rti-test"' > /dev/null; then
        echo "Kind runtime target used an unexpected kubectl context: $make_output" >&2
        exit 1
    fi
done

context_test_bin="$tmp_dir/context-bin"
context_trace="$tmp_dir/context-trace.txt"
mkdir -p "$context_test_bin"
cat > "$context_test_bin/kubectl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail

printf '%s\n' "$*" > "$FAKE_CONTEXT_TRACE"
SH
chmod +x "$context_test_bin/kubectl"

PATH="$context_test_bin:$PATH" \
    KUBECTL_CONTEXT="kind-rti-test" \
    FAKE_CONTEXT_TRACE="$context_trace" \
    runtime_kubectl get namespaces
grep -Fx -- '--context kind-rti-test get namespaces' "$context_trace"
