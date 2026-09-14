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

Apply a `ClusterRole` and binding for the workflow. It permits namespace
creation/deletion and the ordinary workload, Service, ConfigMap, Pod log,
Event, and Endpoint actions required by the runtime scripts.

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
```

Native Kubernetes RBAC has no namespace-prefix selector: `resourceNames`
matches exact names and cannot match `rti-test-`. Pair this binding with the
cluster's authorization webhook (or equivalent admission and authorization
control) so the `rti-runtime-tests` group can create and delete namespaces
only when the name starts with `rti-test-`, and can perform namespaced actions
only in namespaces with that prefix. Do not rely on the `ClusterRole` alone
for this boundary.

The current external gateway test constructs the namespace
`rti-external-gateway-loadbalancer-<RUN_ID>-<ATTEMPT>`, rather than the
`rti-test-` prefix used by the general runtime helper. Align that script with
the prefix policy, or explicitly approve and authorize its current prefix,
before enabling the EKS job. Otherwise the intended prefix restriction will
correctly deny the job.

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

```bash
kubectl get namespace
kubectl get service rti-routingservice -n '<TEST_NAMESPACE>' -o wide
kubectl delete namespace '<TEST_NAMESPACE>' --wait=false
kubectl get namespace '<TEST_NAMESPACE>' --watch
```

After the namespace is gone, verify that the NLB has been reconciled away.
If it remains, use the Service annotations and controller events to identify
the NLB; delete it manually only after confirming it belongs to the failed
test:

```bash
kubectl get events -n '<TEST_NAMESPACE>' --sort-by=.lastTimestamp
aws elbv2 delete-load-balancer \
  --region '<AWS_REGION>' \
  --load-balancer-arn '<NLB_ARN>'
```

Deleting an NLB directly should be an exception. Resolve a stuck namespace or
controller reconciliation failure with the cluster operator so future tests
retain automatic cleanup.
