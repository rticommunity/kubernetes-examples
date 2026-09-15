# AWS NLB runtime test setup

The `eks-nlb-runtime` job in
[`runtime-tests.yml`](../.github/workflows/runtime-tests.yml) runs after a
push to `main`. It creates an internet-facing UDP Network Load Balancer (NLB)
in a non-production EKS cluster, publishes to it from the GitHub-hosted
runner, and deletes the test namespace when the test exits. Enable it only on
a non-production cluster approved for this temporary public exposure.

## Repository configuration

Configure these exact repository values. `RTI_LICENSE` and `AWS_ROLE_ARN` are
GitHub Actions **secrets**; `AWS_REGION` and `EKS_CLUSTER_NAME` are Actions
**variables**.

| Name | Type | Value |
| --- | --- | --- |
| `RTI_LICENSE` | Secret | The base64-encoded contents of the RTI license file, without line wrapping. |
| `AWS_ROLE_ARN` | Secret | ARN of the CI role, such as `arn:aws:iam::<AWS_ACCOUNT_ID>:role/<ROLE_NAME>`. |
| `AWS_REGION` | Variable | Region of the non-production EKS cluster, such as `<AWS_REGION>`. |
| `EKS_CLUSTER_NAME` | Variable | Name of the non-production EKS cluster, such as `<EKS_CLUSTER_NAME>`. |

For example, a repository administrator can configure them from a trusted
workstation:

```bash
gh secret set RTI_LICENSE --body "$(base64 < rti_license.dat | tr -d '\n')"
gh secret set AWS_ROLE_ARN \
  --body 'arn:aws:iam::<AWS_ACCOUNT_ID>:role/<ROLE_NAME>'
gh variable set AWS_REGION --body '<AWS_REGION>'
gh variable set EKS_CLUSTER_NAME --body '<EKS_CLUSTER_NAME>'
```

The workflow requests `id-token: write` only in the EKS job and exchanges the
GitHub OIDC token for `AWS_ROLE_ARN`; it does not store AWS access keys.

## AWS role and EKS access

Create the IAM role's GitHub OIDC trust policy with the subject restricted to
the repository's `main` branch. Replace only the AWS account identifier.

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Federated": "arn:aws:iam::<AWS_ACCOUNT_ID>:oidc-provider/token.actions.githubusercontent.com"
      },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
          "token.actions.githubusercontent.com:sub": "repo:rticommunity/kubernetes-examples:ref:refs/heads/main"
        }
      }
    }
  ]
}
```

Attach only the permission needed by `aws eks update-kubeconfig` and its token
exec plugin. The Kubernetes API authorization comes from the EKS access entry
and RBAC below, not from broader IAM permissions.

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "eks:DescribeCluster",
      "Resource": "arn:aws:eks:<AWS_REGION>:<AWS_ACCOUNT_ID>:cluster/<EKS_CLUSTER_NAME>"
    }
  ]
}
```

As a cluster administrator, map the role into a dedicated Kubernetes group:

```bash
aws eks create-access-entry \
  --cluster-name '<EKS_CLUSTER_NAME>' \
  --principal-arn 'arn:aws:iam::<AWS_ACCOUNT_ID>:role/<ROLE_NAME>' \
  --kubernetes-groups rti-runtime-tests \
  --type STANDARD
```

Apply the following `ClusterRole`, binding, and admission policy for the
workflow. The role grants the actions required by the runtime scripts. Native
Kubernetes RBAC cannot prefix-restrict namespace names: `resourceNames`
matches exact names only. The `ValidatingAdmissionPolicy` and its binding
enforce the `rti-test-` write boundary for requests from the
`rti-runtime-tests` group.

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: rti-runtime-tests
rules:
  - apiGroups: [""]
    resources: ["namespaces"]
    verbs: ["create", "delete", "get"]
  - apiGroups: [""]
    resources: ["configmaps", "services", "pods", "events", "endpoints"]
    verbs: ["create", "delete", "get", "list", "patch", "update", "watch"]
  - apiGroups: [""]
    resources: ["pods/log"]
    verbs: ["get"]
  - apiGroups: ["apps"]
    resources: ["deployments", "statefulsets"]
    verbs: ["create", "delete", "get", "list", "patch", "update", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: rti-runtime-tests
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: rti-runtime-tests
subjects:
  - kind: Group
    name: rti-runtime-tests
    apiGroup: rbac.authorization.k8s.io
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: rti-runtime-tests-namespace-boundary
spec:
  failurePolicy: Fail
  matchConstraints:
    matchPolicy: Equivalent
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "DELETE"]
        resources: ["namespaces"]
        scope: "Cluster"
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE", "PATCH", "DELETE"]
        resources: ["configmaps", "services", "pods", "events", "endpoints"]
        scope: "Namespaced"
      - apiGroups: ["apps"]
        apiVersions: ["v1"]
        operations: ["CREATE", "UPDATE", "PATCH", "DELETE"]
        resources: ["deployments", "statefulsets"]
        scope: "Namespaced"
  matchConditions:
    - name: rti-runtime-tests-group
      expression: "'rti-runtime-tests' in request.userInfo.groups"
  validations:
    - expression: >-
        request.resource.resource == 'namespaces'
        ? (request.operation == 'CREATE'
          ? object.metadata.name.startsWith('rti-test-')
          : request.name.startsWith('rti-test-'))
        : request.namespace.startsWith('rti-test-')
      message: >-
        rti-runtime-tests may create or delete only rti-test-* namespaces and
        may write namespaced test resources only in rti-test-* namespaces.
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: rti-runtime-tests-namespace-boundary
spec:
  policyName: rti-runtime-tests-namespace-boundary
  validationActions: [Deny]
```

The `ValidatingAdmissionPolicy` does not constrain read verbs. `get`, `list`, and `watch` remain broad if RBAC grants them, including Pod logs through `get` on `pods/log`.
Native RBAC cannot prefix-restrict namespace names, so an RBAC prefix does not
isolate any of these reads. A dedicated test cluster is required if this read
exposure is unacceptable. Do not rely on the `ClusterRole` alone for
isolation, and ensure the workflow group has no additional RBAC bindings that
bypass this policy's intended boundary.

The external gateway test constructs a unique namespace such as
`rti-test-loadbalancer-<RUN_ID>-<ATTEMPT>`. The mode, run ID, and attempt keep
parallel or retried runs distinct while retaining the `rti-test-` prefix
required by the authorization boundary.

## NLB prerequisites and exposure

The non-production cluster must run the EKS-managed NLB controller/capability
that recognizes `loadBalancerClass: eks.amazonaws.com/nlb`; where the AWS Load
Balancer Controller is used, it must be installed and healthy. Confirm with
the cluster operator that it supports **UDP** `LoadBalancer` Services and
internet-facing NLBs. The test Service requests UDP port 7400, an
`internet-facing` scheme, and an NLB:

```bash
kubectl get deployment -n kube-system aws-load-balancer-controller
kubectl get svc rti-routingservice -n '<TEST_NAMESPACE>' -o yaml
```

The first command applies only to clusters using the AWS Load Balancer
Controller; EKS-managed NLB capability may not expose that deployment. In
either case, the operator must verify controller health and that the cluster's
network, subnets, security controls, and quota permit an internet-facing UDP
NLB before enabling CI.

During a successful test, UDP port 7400 is publicly reachable through the NLB
long enough for the GitHub-hosted runner to publish a test sample. This is not
a persistent service: the script's exit trap deletes the test namespace, and
the controller should subsequently delete the NLB. Limit the cluster to
non-production use, monitor the test, and investigate any resources that
remain after the workflow completes.

## Run observation and manual cleanup

The workflow is triggered by a push to `main`; it does not declare a manual
dispatch trigger. Observe the most recent post-merge run with:

```bash
gh run list --workflow runtime-tests.yml --branch main --limit 5
gh run watch <RUN_ID> --exit-status
```

If cleanup is interrupted, first identify the namespace and its Service, then
delete the namespace. Substitute only the namespace reported by the workflow.
Before deletion, the runner captures the Service YAML (including annotations
and LoadBalancer hostname) and namespace Events in the workflow artifact.

```bash
kubectl get namespace
kubectl get service rti-routingservice -n '<TEST_NAMESPACE>' -o wide
kubectl delete namespace '<TEST_NAMESPACE>' --wait=false
kubectl get namespace '<TEST_NAMESPACE>' --watch
```

After the namespace is gone, download the artifact from the failed run rather
than querying namespace Events that were deleted with the namespace. Locate
the saved Service annotations, Events, and NLB hostname or identifier:

```bash
gh run download <RUN_ID> -n eks-nlb-runtime-results -D runtime-results-<RUN_ID>
find runtime-results-<RUN_ID> -name rti-routingservice.yaml -o -name events.txt
SERVICE_ARTIFACT="$(find runtime-results-<RUN_ID> -name rti-routingservice.yaml -print -quit)"
EVENTS_ARTIFACT="$(find runtime-results-<RUN_ID> -name events.txt -print -quit)"
grep -E 'hostname:|load-balancer|targetgroup|LoadBalancer' \
  "$SERVICE_ARTIFACT" "$EVENTS_ARTIFACT"
```

Use the stored NLB DNS hostname to locate a remaining load balancer:

```bash
aws elbv2 describe-load-balancers \
  --region '<AWS_REGION>' \
  --query "LoadBalancers[?DNSName=='<NLB_HOSTNAME>'].[LoadBalancerArn,DNSName,State.Code]" \
  --output table
```

If the hostname is unavailable, locate the NLB with the Kubernetes Service
tag recorded by the controller:

```bash
aws resourcegroupstaggingapi get-resources \
  --region '<AWS_REGION>' \
  --resource-type-filters elasticloadbalancing:loadbalancer \
  --tag-filters Key=kubernetes.io/service-name,Values='<TEST_NAMESPACE>/rti-routingservice' \
  --query 'ResourceTagMappingList[].ResourceARN' \
  --output text
```

Delete an NLB manually only after confirming one of those stored identifiers
belongs to the failed test:

```bash
aws elbv2 delete-load-balancer \
  --region '<AWS_REGION>' \
  --load-balancer-arn '<NLB_ARN>'
```

Deleting an NLB directly should be an exception. Resolve a stuck namespace or
controller reconciliation failure with the cluster operator so future tests
retain automatic cleanup.
