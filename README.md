# Kubernetes Example Configurations for RTI Connext DDS

[![CI/CD Pipeline](https://github.com/rticommunity/kubernetes-examples/workflows/CI%2FCD%20Pipeline/badge.svg)](https://github.com/rticommunity/kubernetes-examples/actions)
[![RTI Connext](https://img.shields.io/badge/RTI%20Connext-7.7.0-green.svg)](https://community.rti.com/documentation/rti-connext-770)

This repository provides Kubernetes configurations for RTI Connext DDS networking patterns and deployment strategies.

## Examples

| Example | Description |
| --- | --- |
| [pod_to_pod_multicast_disc](pod_to_pod_multicast_disc/) | Pod-to-pod communication using multicast discovery. |
| [pod_to_pod_unicast_disc](pod_to_pod_unicast_disc/) | Pod-to-pod communication using single or redundant Cloud Discovery Services. |
| [intra_pod_shmem](intra_pod_shmem/) | Shared-memory communication between containers in one pod. |
| [external_to_pod_gw](external_to_pod_gw/) | External-to-pod connectivity through a NodePort Routing Service gateway. |
| [external_to_pod_lb_gw](external_to_pod_lb_gw/) | External-to-pod connectivity through a load-balanced Routing Service gateway. |

## Deploying an example

All example manifests use the fixed `rti-examples` namespace. From the
repository root, create the namespace and RTI license ConfigMap:

```bash
kubectl create namespace rti-examples
kubectl create configmap rti-license --from-file=rti_license.dat -n rti-examples
```

Deploy the single Cloud Discovery Service unicast example:

```bash
kubectl apply -f pod_to_pod_unicast_disc/rticlouddiscoveryservice.yaml
kubectl apply -f pod_to_pod_unicast_disc/rtiddsping_cds_pub.yaml
kubectl apply -f pod_to_pod_unicast_disc/rtiddsping_cds_sub.yaml
```

See the individual example READMEs for [multicast](pod_to_pod_multicast_disc/),
[HA unicast](pod_to_pod_unicast_disc/), [shared memory](intra_pod_shmem/), and
[gateway-specific](external_to_pod_gw/) setup.

## Running integration tests

Set `RTI_LICENSE_FILE` to a valid local RTI license. The full local Kind suite
runs unicast, multicast, shared-memory, and NodePort gateway checks. The Make
target creates the fixed `rti-test` Kind cluster before running the suite:

```bash
RTI_LICENSE_FILE=/path/to/rti_license.dat make test-kind-runtime
RTI_LICENSE_FILE=/path/to/rti_license.dat make test-single CASE=pod_to_pod_unicast_disc
```

The runners create and remove their own dynamic test namespaces. The
LoadBalancer gateway test requires an AWS NLB-capable non-production cluster;
for its setup and invocation, see the
[AWS NLB runtime test setup](docs/aws-nlb-runtime-testing.md).

## License

This project is licensed under RTI License. See [LICENSE](LICENSE).
