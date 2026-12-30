# savant-dataplane

Helm chart that installs the Savant dataplane into a customer-managed Kubernetes cluster.

## What it installs

| Component | Kind | Purpose |
|---|---|---|
| `agent` | Deployment | Orchestrator that talks to Savant's control plane |
| `analytic-engine` | StatefulSet | Spark driver that submits jobs to the standalone cluster |
| `tei` | Deployment | Text embeddings inference server for Savant's GenAI features |
| `genai` | Deployment | Savant's AI service — see [GenAI](#genai) |
| `spark` (master + workers) | StatefulSets | Standalone Spark cluster for analytic workloads |
| `zookeeper` | StatefulSet | HA coordination for the Spark cluster |
| `spark-operator` | Deployment | Reconciles SparkApplication CRs submitted by the runtime |
| `savant-config` | ConfigMap | Non-sensitive agent config (agent ID, bucket, region, stack) |
| `savant-secrets` | Secret | Optional, holds the customer-generated STS External ID |
| `gcp-credential-config` | ConfigMap | Savant control-plane WIF credential-config (non-sensitive) |
| ServiceAccounts, Roles, RoleBindings | | One identity per workload — see [Service accounts](#service-accounts) |
| NetworkPolicies | | Limit which pods can connect to each other — see [Network policies](#network-policies) |
| `warmup-pods` | PriorityClass | Low (negative) priority for warm-pool pre-warming pods, so they yield to real workloads under resource pressure |

## Prerequisites

You will need:

- **Kubernetes 1.27+** on Amazon EKS with an OIDC provider (required for IRSA).
- **Three node groups**, each labeled with `pool.savant.io/type`:
  - `service` — long-running services (agent, operator, ZooKeeper, Spark master). 4 vCPU / 16 GiB, **minimum 3 nodes** (ZooKeeper and Spark master each run 3 replicas with hard per-host anti-affinity; spread across 3 AZs for quorum resilience).
  - `runtime` — memory-bound workloads (analytic-engine, TEI). 8 vCPU / 32 GiB family.
  - `spark` — Spark compute workers. 16 vCPU / 64 GiB family, typically Spot.
- **Cluster autoscaler** (or Karpenter) installed. Savant workloads are sized to drive node-level scale-out.
- **EBS CSI driver** installed so PVCs (ZK, TEI cache) can bind.
- **An IAM role (`savant-agent`)** whose trust policy admits the subjects
  `system:serviceaccount:<release-namespace>:savant-*`. This is what IRSA binds to the chart's ServiceAccounts — see [Service accounts](#service-accounts) for the trust policy.
- **A WIF credential-config JSON** delivered by Savant. This authenticates customer pods to Savant's control-plane services without storing any long-lived secret in the cluster.

Your Savant account team provides the full deployment guide covering IAM policies, VPC requirements, and the onboarding values file for your agent.

## Install

Add the chart repository:

```bash
helm repo add savant https://savantlabs.github.io/helm-charts
helm repo update
```

Create a `my-values.yaml` with the values Savant provides in your onboarding file, plus anything your environment requires:

```yaml
savantConfig:
  agentId: "<your-agent-id>"
  cloudProvider: aws
  aws:
    region: us-west-2
    roleArn: arn:aws:iam::111122223333:role/savant-agent
    bucketName: savant-agent-<your-agent-id>
    externalId: "<customer-generated-external-id>"   # optional; see below
  controlPlane:
    credentialConfig: |
      {
        "type": "external_account",
        "audience": "...",
        "...": "..."
      }
```

Install:

```bash
helm install savant-dataplane savant/savant-dataplane \
  --namespace savant --create-namespace \
  -f my-values.yaml
```

The release name and namespace can be any values you prefer; the examples throughout this README assume `savant` for both. The namespace you install into must match the IRSA trust policy subject.

## Values reference

Only values you are expected to set or override are listed. Subchart values (ZooKeeper, Spark, Spark Operator) follow their upstream charts' contracts; see the linked documentation below.

### `savantConfig`

| Key | Default | Description |
|---|---|---|
| `agentId` | `""` | Your Savant agent ID. Required. |
| `cloudProvider` | `aws` | Customer cloud. Only `aws` is supported today. |
| `aws.region` | `""` | AWS region for SDK clients. Required when `cloudProvider=aws`. |
| `aws.roleArn` | `""` | IAM role ARN for IRSA. Required when `cloudProvider=aws`. |
| `aws.bucketName` | `""` | S3 bucket used for agent staging/artifact storage. Required when `cloudProvider=aws`. |
| `aws.externalId` | `""` | Optional customer-generated STS External ID. If set, rendered into the `savant-secrets` Secret and consumed by the analytic-engine for cross-account role assumption. |
| `controlPlane.credentialConfig` | `""` | GCP Workload Identity Federation credential-config JSON. Delivered by Savant; contains no long-lived secrets. |
| `controlPlane.existingCredentialConfigMap` | `""` | Alternative: reference a ConfigMap you manage yourself (External Secrets Operator, Vault CSI, etc.) containing `credential-config.json`. |
| `telemetry.otlpEndpoint` | `""` | Optional OTLP gRPC endpoint for trace export. Leave empty to disable, or point at your cluster's collector (for example `http://otel-collector.observability:4317`). |
| `telemetry.remoteWrite.enabled` | `true` | Deploys a [Grafana Alloy](https://grafana.com/docs/alloy/) pod that scrapes Savant Spring Boot pods and forwards the samples to Savant's hosted receiver so support can diagnose issues without remote shell access. Set to `false` to keep all telemetry inside your VPC — the dataplane functions identically, only Savant-side support visibility changes. |
| `telemetry.remoteWrite.endpoint` | `https://metrics.savantlabs.io/api/v1/push` | Prometheus remote_write receiver. The default is the Savant hosted receiver; Savant's `savant-onboarding.yaml` can override it for you. |

### `agent`, `analyticEngine`, `tei`, `genai`

Each exposes the same shape. Override `image.tag` only if Savant support has directed you to a specific version; otherwise accept the chart defaults.

| Key | Description |
|---|---|
| `<component>.enabled` | Disable a component (not recommended except for testing). |
| `<component>.replicaCount` | Replica count. Defaults are `1` for every component. |
| `<component>.resources` | Standard Kubernetes resource requests/limits. Chart defaults are sized against the node-pool specs above. |
| `<component>.nodeSelector` | Defaults to the pool the component is intended for. |
| `<component>.image.tag` | Pinned; do not change unless directed. |

### TEI persistence

| Key | Default | Description |
|---|---|---|
| `tei.persistence.enabled` | `true` | Mount a PVC for the HuggingFace model cache so pod restarts don't re-download. |
| `tei.persistence.size` | `10Gi` | PVC size. |
| `tei.persistence.storageClass` | *(unset)* | Uses the cluster's default StorageClass. Override here or use `global.storageClass` to drive all subcharts at once. |

### GenAI

`genai` is the service behind Savant's AI features. It embeds text against the in-cluster `tei` service rather than any external embedding API, so document content stays inside your VPC, and it stores conversations in the same S3 bucket the agent uses, via the same IRSA credentials.

| Key | Default | Description |
|---|---|---|
| `genai.enabled` | `true` | Deploy the GenAI service. |
| `genai.springProfiles` | `prod,vpc-prod` | Selects the dataplane configuration. Do not change unless directed. |
| `genai.service.port` | `8080` | Cluster-internal port for the service. |

The pod takes roughly three minutes to become ready on a cold start; its `startupProbe` allows for that. Two optional objects let you adjust its configuration without a chart upgrade — create either in the release namespace and restart the deployment:

| Object | Kind | Purpose |
|---|---|---|
| `genai-env` | ConfigMap | Extra environment variables |
| `genai-secrets` | Secret | Extra environment variables holding credentials |

Neither is managed by this chart, so `helm upgrade` leaves them untouched. Both can *add* variables; they cannot override the ones the chart sets, since a container's own `env` wins on key conflicts.

GenAI runs analysis code in short-lived sandbox pods it creates in the release namespace. GenAI itself runs as `savant-genai`, which may manage those pods and nothing else. The sandboxes run as the chart's `sandbox` ServiceAccount, which mounts no token, has no RBAC and carries no IAM role, so code in a sandbox cannot reach the Kubernetes API or your cloud credentials.

### Service accounts

Each workload runs under its own ServiceAccount, with only the access it uses:

| ServiceAccount | Used by | Kubernetes access (release namespace only) | IAM role | Savant control plane |
|---|---|---|---|---|
| `savant-agent` | agent | Read everything except Secrets and RBAC objects (built-in `view` role); create and delete pods and Jobs; restart and scale workloads | yes | yes |
| `savant-runtime` | analytic-engine, its job pods, SparkApplication driver and executor pods | SparkApplications; pods, ConfigMaps, Services and volume claims for Spark executors; pod logs | yes | yes |
| `savant-genai` | genai (when `genai.enabled`) | Sandbox pods and their volume claims, including exec into them; read its own workload | yes | yes |
| `savant-spark` | Spark master and workers | None, no token mounted | yes | no |
| `operations` | Maintenance Jobs launched by the agent | Read everything except Secrets and RBAC objects (built-in `view` role); change and remove workloads, Jobs, SparkApplications, ConfigMaps, Services and volume claims | no | no |
| `sandbox` | GenAI sandbox pods | None, no token mounted | no | no |
| `tei` | Embeddings server | None, no token mounted | no | no |
| `warm-pool` | Warm-pool placeholder pods | None, no token mounted | no | no |

Nothing in the chart is granted access outside the release namespace, apart from what the Spark Operator subchart needs to read nodes and its own CRDs.

The ServiceAccounts named `savant-*` are the ones annotated with `savantConfig.aws.roleArn`. The role's trust policy admits them with one pattern, so the policy does not change when a later chart version adds or splits a workload:

```json
{
  "Effect": "Allow",
  "Principal": { "Federated": "arn:aws:iam::<ACCOUNT_ID>:oidc-provider/<OIDC_ISSUER_HOST>" },
  "Action": "sts:AssumeRoleWithWebIdentity",
  "Condition": {
    "StringLike":   { "<OIDC_ISSUER_HOST>:sub": "system:serviceaccount:<release-namespace>:savant-*" },
    "StringEquals": { "<OIDC_ISSUER_HOST>:aud": "sts.amazonaws.com" }
  }
}
```

A trust policy that lists the four `savant-*` subjects one by one under `StringEquals` works as well.

### Network policies

With `networkPolicy.enabled` (the default), the chart installs NetworkPolicies that limit traffic between pods in the release namespace.

| Pods | Accept connections from | May connect to |
|---|---|---|
| Savant workloads: agent, analytic-engine, GenAI, Spark, ZooKeeper, the Spark Operator, the metrics forwarder, and the Spark and job pods they start | Each other | Anything |
| `tei` | Savant workloads, on port 80 | Anything |
| GenAI sandbox pods | Pods labeled `sandbox.savant.io/manager: "true"`, on port 8080. The chart sets the label on GenAI | Only the egress proxy on port 3128. No proxy is installed, so nothing |
| Warm-pool placeholder pods | Nothing | Anything |

Pods in other namespaces cannot connect to any pod in the release namespace. Egress is restricted for sandbox pods only, because they run model-written code: a sandbox cannot reach the internet, your network, the node metadata endpoint, cluster DNS or any other pod. The other workloads keep unrestricted egress, which connectors and the Savant control plane need.

**Your cluster must enforce NetworkPolicy.** The policies are plain `networking.k8s.io/v1` objects, and a network plugin that does not enforce them ignores them without an error. On Amazon EKS with the VPC CNI, enforcement is off by default: set `enableNetworkPolicy: "true"` in the VPC CNI add-on configuration. Calico and Cilium enforce policies as installed. To check, start a pod labeled as a sandbox and try the Spark master; the connection must fail:

```bash
kubectl run netpol-check --namespace savant --rm -i --restart=Never \
  --labels savant.io/component=sandbox \
  --image us-docker.pkg.dev/savant-prod/gcr.io/bitnami-compat/spark:4.3.0-r1 \
  --command -- bash -c 'timeout 5 bash -c "</dev/tcp/spark-master-svc/7077" && echo "OPEN: policies are not enforced" || echo "blocked"'
```

**Egress proxy.** No proxy is installed. The label `app.kubernetes.io/component: egress-proxy` and port 3128 are reserved: a pod in the release namespace that carries the label accepts sandbox traffic on that port, so an HTTP proxy with a hostname allowlist can be added later without changing the policies. Sandboxes cannot use cluster DNS, so they must be given the proxy by IP address; the proxy resolves hostnames for them.

**Your own tooling.** NetworkPolicies add up, so you can admit other clients with policies of your own. For example, to let a Prometheus in the `monitoring` namespace scrape the workloads:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-prometheus
  namespace: savant
spec:
  podSelector: {}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: monitoring
```

Set `networkPolicy.enabled=false` to install no NetworkPolicies at all.

### Agent scratch storage

The agent stages source file downloads (e.g. multi-GB OneDrive or CSV files) on local scratch before processing. By default this is a dedicated per-pod volume, provisioned when the pod starts and deleted when it stops, so large files do not consume the node's ephemeral storage and cannot evict the pod. The volume is bound after the pod is scheduled, so it lands in the pod's availability zone and is never pinned across restarts.

| Key | Default | Description |
|---|---|---|
| `agent.persistence.enabled` | `true` | Provision a dedicated scratch volume per pod for staged file downloads. Set `false` to use an `emptyDir` on the node disk instead (requires a service node pool with enough disk for your largest source file). |
| `agent.persistence.size` | `100Gi` | Scratch volume size. Should comfortably exceed your largest single source file plus extraction overhead. |
| `agent.persistence.storageClass` | *(unset)* | Uses the cluster's default StorageClass. Override here or use `global.storageClass` to drive all subcharts at once. |

### Subchart passthrough

All top-level keys below are passed directly to the upstream subchart. Do not change them unless you have a specific reason.

- `zookeeper.*` — [Bitnami ZooKeeper](https://artifacthub.io/packages/helm/bitnami/zookeeper)
- `spark.*` — Bitnami Spark (vendored fork under `charts/spark/`; see `charts/spark/SAVANT_PATCHES.md`)
- `spark-operator.*` — Kubeflow Spark Operator (vendored fork under `charts/spark-operator/`; see `charts/spark-operator/SAVANT_PATCHES.md`). By default the operator watches only the release namespace and gets a namespaced `Role` / `RoleBinding`. Set `spark-operator.spark.jobNamespaces` to `[""]` to watch all namespaces instead, which needs cluster-wide RBAC.
- `alloy.*` — [Grafana Alloy](https://artifacthub.io/packages/helm/grafana/alloy). Only deployed when `savantConfig.telemetry.remoteWrite.enabled=true`. The chart renders its config (ConfigMap `savant-metrics-forwarder-config`) and a namespace-scoped `Role` / `RoleBinding` itself, so the subchart's own ConfigMap and ClusterRole are disabled in the values. The values also mount a projected ServiceAccount token (audience `savant-metrics`) that the forwarder presents to the receiver.

#### Prometheus scrape annotations

Savant's Spring Boot pods (`agent`, `analytic-engine`, `genai`) carry the standard Prometheus opt-in annotations:

```yaml
prometheus.io/scrape: "true"
prometheus.io/port: "8080"
prometheus.io/path: "/actuator/prometheus"
```

The supporting workloads expose metrics through their own exporters and opt in the same way:

| Workload | Port | Path | Enabled by |
| --- | --- | --- | --- |
| `agent`, `analytic-engine` | `8080` | `/actuator/prometheus` | always (Spring Boot Micrometer) |
| `genai` | `8080` | `/genai/actuator/prometheus` | when `genai.enabled` (served under the `/genai` context path) |
| `tei` | `80` | `/metrics` | always (Text Embeddings Inference) |
| `spark` master & worker | `containerPorts.http` | `/metrics/` | `spark.metrics.enabled` |
| `zookeeper` | `9141` | `/metrics` | `zookeeper.metrics.enabled` |

The in-chart Alloy forwarder discovers pods this way, and if you run your own Prometheus in the same cluster you can scrape them the same way — no extra chart flag needed. To keep a workload out of the metrics stream, drop its `prometheus.io/scrape` annotation (or set the exporter's `*.metrics.enabled` to `false`).

## Upgrade

```bash
helm repo update
helm upgrade savant-dataplane savant/savant-dataplane \
  --namespace savant \
  -f my-values.yaml
```

#### Upgrading to 1.1.0

Before 1.1.0 every workload ran as `savant-agent`. From 1.1.0 the analytic-engine, GenAI and Spark run under their own ServiceAccounts (see [Service accounts](#service-accounts)), and three of them assume your IAM role. Do these before upgrading:

1. Update the IAM role's trust policy to admit `system:serviceaccount:<release-namespace>:savant-*`, as shown under [Service accounts](#service-accounts). The change is additive: the running `savant-agent` pods keep working.
2. Ask your Savant account team to confirm the new identities are enabled for your agent on the Savant control plane.
3. Re-run `scripts/preflight/validate-savant-dataplane-aws.sh`; it fails if the trust policy does not admit the new subjects.

The upgrade restarts the agent, analytic-engine, GenAI and the Spark masters and workers. No values change is needed.

#### Upgrading to 1.1.1

1.1.1 adds [network policies](#network-policies) and removes the NetworkPolicies the Spark and ZooKeeper subcharts used to install, which admitted any client.

- If your cluster enforces NetworkPolicy, pods in other namespaces lose access to the release namespace. Add a policy of your own for anything that needs it, such as a Prometheus that scrapes the workloads.
- If it does not, nothing changes until you turn enforcement on. Upgrade the chart first, then turn enforcement on.
- GenAI no longer holds `pods/proxy` on sandbox pods.
- The agent no longer holds the built-in `admin` role. It reads through the built-in `view` role and may create and delete pods and Jobs, and restart and scale workloads. It cannot read Secrets, open exec sessions, or change Roles, RoleBindings or NetworkPolicies.
- The `operations` ServiceAccount, which maintenance Jobs run as, no longer holds the built-in `admin` role either. It reads through the `view` role and may change and remove workloads, Jobs, SparkApplications, ConfigMaps, Services and volume claims. It cannot read Secrets, open exec sessions, or change Roles, RoleBindings, ServiceAccounts or NetworkPolicies.

No values change is needed. The upgrade restarts the agent, analytic-engine, GenAI and the embeddings server.

#### Upgrading to 1.2.0

1.2.0 moves the Spark cluster from Apache Spark 3.5.6 to 4.3.0. The analytic-engine release that runs on Spark 4.3.0 needs this chart version, and this chart version needs that release, so upgrade at the time your Savant account team gives you.

- The upgrade restarts every Savant workload, the Spark masters and workers included. Analyses that are running can fail and can be run again once the pods are ready, so upgrade when none are running.
- The Spark image comes from a new repository, `us-docker.pkg.dev/savant-prod/gcr.io/bitnami-compat/spark`. If you mirror images or allow them by name, add it. If your values override `spark.image`, remove the override or point it at the new image.

No other values change is needed.

#### Upgrading to 1.2.1

From 1.2.1 the metrics forwarder sends a short-lived ServiceAccount token with every request to Savant's receiver, which uses it to confirm which cluster the samples come from. Kubernetes issues and renews the token. Its audience is `savant-metrics`, so neither the Kubernetes API nor your cloud provider accepts it.

The receiver checks the token against your cluster's ServiceAccount issuer, the same public endpoint the dataplane already uses to authenticate to the Savant control plane.

No values change is needed. The upgrade restarts the metrics forwarder, the agent, analytic-engine, GenAI and the embeddings server.

The `savantConfig` values contract may evolve between `0.x.y` minor versions. Review the chart's release notes before upgrading across a minor bump.

Rollback a failed upgrade:

```bash
helm rollback savant-dataplane --namespace savant
```

## Uninstall

```bash
helm uninstall savant-dataplane --namespace savant
```

Helm will delete the release's resources but will **leave PersistentVolumeClaims** in place by default — this preserves ZooKeeper quorum data and the TEI model cache. Remove them explicitly if you want a clean wipe:

```bash
kubectl delete pvc --namespace savant -l app.kubernetes.io/instance=savant-dataplane
```

## Troubleshooting

**`WebIdentityErr: AccessDenied` in agent, analytic-engine, GenAI or Spark logs.**
The IAM role's trust policy does not admit the ServiceAccount subject the pod runs as. Verify the subject condition is `system:serviceaccount:<your-namespace>:savant-*` under `StringLike` (see [Service accounts](#service-accounts)), and that the OIDC provider ARN in the trust policy matches your cluster's OIDC issuer URL.

**ZooKeeper quorum never forms (pods restart in a loop).**
The three ZK pods are anti-affinity-spread across nodes. If your cluster has only one availability zone or if the service node group is too small, the scheduler cannot place all three. Scale the service node group up, or reduce `zookeeper.replicaCount` to `1` for a non-HA install.

**Spark master pod stuck `Pending`.**
Check `kubectl describe pod spark-master-0`. Common causes: service pool is full (add capacity), or a required volume's StorageClass isn't available (set `global.storageClass` or `spark.master.persistence.storageClass`).

**TEI pod stuck `Pending` with "Insufficient memory".**
TEI requests `12Gi` on the `runtime` pool. The runtime node group must have room; either add a node or shrink `tei.resources.requests.memory` to match your available capacity.

**`genai` pod restarts before it ever becomes ready.**
Cold start takes about three minutes, and the `startupProbe` is sized for that. If it is still being killed, the pod is likely blocked reaching a dependency — check `kubectl logs deploy/genai` for repeated connection timeouts, and confirm the in-cluster `tei` service is running, since GenAI embeds against it.

**Agent rolling-restart of analytic-engine fails.**
The agent expects the analytic-engine StatefulSet to be named exactly `analytic-engine`. The chart hardcodes that name; if you are overriding it, don't.

## Support

This chart is published for Savant customers. For product and deployment support, contact your Savant account team.

Security reports: see the repository's [SECURITY.md](https://github.com/savantlabs/helm-charts/blob/main/SECURITY.md).
