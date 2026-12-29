# MCPG Helm Chart

Production-grade Helm chart for deploying the [Model Context Protocol Gateway](https://mcpg.dev/docs/gateway/) on Kubernetes.

## Prerequisites

- Kubernetes 1.26+
- Helm 3.x

## Install

Take `<chart-version>` from the chart's newest release in
[mcpg-dev/charts](https://github.com/mcpg-dev/charts/releases).

One replica (quick start):

<!-- install-test -->
```bash
helm install mcpg oci://ghcr.io/mcpg-dev/charts/mcpg --version <chart-version>
```

More than one replica needs a coordinator plugin, and the coordinators need an
Enterprise licence. The next two examples declare a deployment that is not for
production, which needs no licence. In production, leave out that line and give
the gateway your licence with `extraConfig.license`.

Three replicas with the bundled NATS:

<!-- install-test -->
```bash
helm install mcpg oci://ghcr.io/mcpg-dev/charts/mcpg --version <chart-version> \
  --set replicaCount=3 \
  --set nats.enabled=true \
  --set extraConfig.license.non_production_use=true
```

Three replicas with the bundled Redis:

<!-- install-test -->
```bash
helm install mcpg oci://ghcr.io/mcpg-dev/charts/mcpg --version <chart-version> \
  --set replicaCount=3 \
  --set redis.enabled=true \
  --set extraConfig.license.non_production_use=true
```

From a values file:

```bash
helm install mcpg oci://ghcr.io/mcpg-dev/charts/mcpg --version <chart-version> -f my-values.yaml
```

## Upgrade

`helm upgrade` rolls the gateway pods only when the rendered config changes:
the `checksum/config` annotation hashes the ConfigMap data, not the chart
version, so a version-only bump leaves the pods in place. The one exception
is the upgrade onto the chart that introduced the data-only hash — the
annotation's form changes and the pods roll once; later version-only bumps
do not roll them.

The gateway runs in `/var/lib/mcpg`, a writable mount that is always present:
the PVC when `persistence.enabled`, otherwise an `emptyDir`. Relative paths in
the config (the default audit sink's `./mcpg-audit.log`) resolve there, and the
plugin caches default to `/var/lib/mcpg/plugin-cache`. Without persistence,
what the gateway writes there is lost when the pod is replaced. The upgrade
onto a chart that adds this mount changes the pod spec, so the pods roll once.

With `cluster.kind: nats` or `redis`, the chart adds the coordinator plugin to
`plugins[]` unless an entry already names it under `id` or `ref`. An entry a
release added for it stays as it is and is not duplicated.

The chart's `appVersion` is the gateway image tag it installs. A gateway
upgrade is a chart upgrade, or `image.tag` set to the release to run.

The chart's default `config.governance.policy.tool_access.default_minimum_trust`
is `header_asserted`: a binding that names no `governance.minimum_trust` of its
own refuses anonymous callers. Charts before this default set
`unauthenticated`. A release that relied on it for public tools gives each of
them `governance.minimum_trust: unauthenticated` (see the example under
[MCPG Configuration](#mcpg-configuration)); setting the default back to
`unauthenticated` opens every binding without a floor of its own to anonymous
callers.

## Uninstall

```bash
helm uninstall mcpg
```

---

## Deployment Modes

MCPG supports two deployment topologies. The chart auto-wires the correct backends based on your configuration.

### Single-Instance

Default. All state is in-memory, delivery bus is in-process. Suitable for development and low-traffic production with acceptable restart-on-failure semantics.

```yaml
replicaCount: 1
# No NATS or Redis needed — stores default to memory
```

### Multi-Instance

Requires a distributed backend for session/pipeline/task stores and the delivery bus. Without one, each replica runs as an independent gateway: a task or a suspended request (one that waits for input) is visible only on the instance that holds it, and notifications (list changes, task status, resource updates) reach only the `subscriptions/listen` streams of the instance that raised them.

**The chart enforces this at render time.** `replicaCount > 1` (or `autoscaling.enabled=true`) with no coordination backend configured fails `helm template` / `helm install` with remediation steps. Any of the options below satisfies the requirement, as does a custom `cluster:` block under `config:` or `extraConfig:` (see [Backend Auto-Wiring](#backend-auto-wiring)) — the chart takes an operator-supplied cluster block as authoritative and does not validate its contents.

**Clustered state is sealed by default.** On every auto-wired path (Options A–D below) the rendered `cluster:` block sets `state_encryption_key_env: MCPG_CLUSTER_STATE_KEY` and the deployment injects that env var from a Secret: `cluster.stateEncryption.existingSecret` when set (key `cluster.stateEncryption.secretKey`, default `state-key`), otherwise a chart-created Secret `<fullname>-cluster-state` holding a generated key (32 random bytes, URL-safe base64 — the format the gateway accepts). Helm `lookup` keeps the generated key stable across `helm upgrade`, but a plain `helm template` mints a fresh key every render — GitOps / template-only pipelines must pin `existingSecret`. A custom `cluster:` block under `config:` / `extraConfig:` is rendered as-is: set `state_encryption_key_env` there yourself (delivering the env var via `extraEnv`) or set `allow_plaintext_state: true`, or the gateway refuses to boot.

**The coordinator is a plugin.** `cluster.kind: nats` or `redis` selects a coordinator the gateway image does not carry, and the gateway refuses to boot until a `plugins[]` entry loads it. Whatever sets the kind (Options A–D, `config.cluster` or `extraConfig.cluster`), the chart adds the entry for `dev.mcpg.cluster.<kind>` unless your config already has one with that `id` or `ref`, and sets `gateway.plugin_registry.cache_dir` to `/var/lib/mcpg/plugin-cache` unless you set it. Each replica pulls the plugin when it starts, from `ghcr.io/mcpg-dev/plugins` by default (`global.image.*` moves it with the image), so the pods need egress to that registry or to your mirror of it. The coordinators are Enterprise plugins: the gateway loads one only under a licence that entitles `cluster.*` plugins, or, outside production, with `license.non_production_use: true` (for example `extraConfig.license.non_production_use: true`).

**Option A — Bundled NATS (recommended)**

Deploys a NATS server as a subchart with JetStream enabled for KV storage.

```yaml
replicaCount: 3
nats:
  enabled: true
  config:
    jetstream:
      enabled: true
      memoryStore:
        maxSize: 256Mi
      fileStore:
        maxSize: 1Gi
```

**Option B — Bundled Redis**

Deploys a Redis instance as a subchart.

```yaml
replicaCount: 3
redis:
  enabled: true
  architecture: standalone
  auth:
    enabled: false
  master:
    persistence:
      enabled: true
      size: 1Gi
```

**Option C — External NATS**

Connect to an existing NATS cluster.

```yaml
replicaCount: 3
externalNats:
  enabled: true
  url: "tls://nats.prod.internal:4222"
  credentialsPath: "/etc/nats/creds"
  kvBucket: "mcpg_sessions"
  kvKeyPrefix: "mcpg"
```

**Option D — External Redis**

Connect to an existing Redis instance.

```yaml
replicaCount: 3
externalRedis:
  enabled: true
  url: "rediss://redis.prod.internal:6380"
  keyPrefix: "mcpg"
  poolSize: 8
  existingSecret: "redis-credentials"
  existingSecretKey: "redis-password"
```

### Backend Auto-Wiring

When a distributed backend is available (bundled subchart or external), the chart automatically renders the top-level `cluster:` block. Every capability — sessions, pipelines, tasks, subscriptions, delivery, cancellation — inherits the cluster plugin's connection (Phase 6c-10, 2026-05-02).

```yaml
nats:
  enabled: true        # → renders `cluster: { kind: nats, servers: [nats://nats:4222], node: { id: ${env.HOSTNAME} } }`
# OR:
redis:
  enabled: true        # → renders `cluster: { kind: redis, url: redis://redis:6379, key_prefix: mcpg:cluster: }`
# OR external:
externalNats:
  enabled: true
  url: "nats://nats.prod.internal:4222"
```

The nats coordinator refuses to start without an id unique to each replica. The auto-wired block takes the pod name, which the container runtime exports as `HOSTNAME`. A nats block you supply under `config.cluster`, or under `extraConfig.cluster` with no bundled or external NATS enabled, must set `node.id` itself.

**Per-capability override** is now in-process only (`memory` / `file`). It exists to pin a specific capability away from the cluster — e.g., session state on local disk instead of redis:

```yaml
extraConfig:
  mcp:
    configurations:
      sessions:
        store:
          kind: file
          dir: /var/lib/mcpg/sessions
```

For redis or nats capability state, set `cluster.kind` once — operators cannot open per-capability redis / nats connections in-gateway. The previous `storeBackend.{sessionStore,pipelineStore,taskStore}` knobs are gone.

**Custom cluster config** (TLS, replicas, lease TTLs, …) goes under `extraConfig.cluster:`. The chart renders that block as-is, so it must name the state-encryption key itself, and `extraEnv` delivers the key (URL-safe base64 of 32 bytes, e.g. `head -c32 /dev/urandom | basenc --base64url`) from a Secret you create. The gateway refuses a clustered boot without one. The chart still adds the coordinator's `plugins[]` entry, and the licence requirement above applies:

```yaml
extraConfig:
  cluster:
    kind: redis
    url: rediss://redis-cluster.svc:6380
    key_prefix: "mcpg:prod:"
    lease_ttl_ms: 60000
    peer_ttl_ms: 90000
    state_encryption_key_env: MCPG_CLUSTER_STATE_KEY
extraEnv:
  - name: MCPG_CLUSTER_STATE_KEY
    valueFrom:
      secretKeyRef:
        name: mcpg-cluster-state
        key: state-key
```

---

## MCPG Configuration

The `config` block in values.yaml is rendered verbatim as `/etc/mcpg/config.yaml`. See the [configuration reference](https://mcpg.dev/docs/gateway/docs/configuration.md) for all options.

```yaml
config:
  gateway:
    server:
      bind_address: "0.0.0.0:8787"
      mcp_path: /mcp
      health_path: /health
      allowed_origins:
        - "https://app.example.com"
      session_idle_timeout_ms: 900_000

  observability:
    enabled: true
    logs:
      enabled: true
      level: info
      sinks:
        - kind: stderr
          config:
            format: json
    metrics:
      enabled: true
      sinks:
        - kind: dev.mcpg.observability.prometheus   # serves /metrics
          config:
            path: /metrics

  plugins:
    # The image carries no plugins; the gateway fetches this one at boot.
    - id: dev.mcpg.observability.prometheus
      class: metrics_sink
      source: { oci: "ghcr.io/mcpg-dev/plugins/observability-prometheus:protocol-1" }

  governance:
    policy:
      tool_access:
        # Every binding that names no floor of its own is `verified`.
        default_minimum_trust: verified

    access:
      oidc_oauth:
        token_source:
          kind: authorization_bearer
        providers:
          - issuer: "https://login.example.com/"
            audiences: ["mcpg"]
            verification:
              kind: oidc_jwks
              allowed_algs: ["RS256"]

  mcp:
    capabilities:
      tools:
        - name: weather.get_forecast
          description: Get weather forecast
          # A public tool lowers its own floor; `tool_access.rules[]` match
          # one exact name each, never a pattern.
          governance:
            minimum_trust: unauthenticated
          backend:
            kind: http
            url: http://weather-svc:8080/api/forecast
            method: post
            timeout_ms: 5000
```

The `extraConfig` block is deep-merged on top and can be used to set advanced fields or force-override auto-wired values (nats, redis, store sections). For example, to write the audit log to a fixed file on the data volume instead of `./mcpg-audit.log`:

```yaml
extraConfig:
  governance:
    audit:
      sinks:
        - kind: dev.mcpg.builtin.audit.local-file
          config:
            path: /var/lib/mcpg/audit.log
```

### Environment Variable Overrides

Any mcpg config field can be overridden via environment variables with the `MCPG_` prefix and `__` separator for nested keys:

```yaml
extraEnv:
  - name: MCPG_OBSERVABILITY__LOGS__LEVEL
    value: debug
  - name: MCPG_GATEWAY__SERVER__SESSION_IDLE_TIMEOUT_MS
    value: "1800000"
  - name: MPP_SECRET_KEY
    valueFrom:
      secretKeyRef:
        name: mcpg-payment-secrets
        key: mpp-secret
```

---

## Parameters

### Image

The reference is composed as `<registry>/<repositoryPrefix>/<repository>:<tag>`,
so the default resolves to `ghcr.io/mcpg-dev/mcpg:<appVersion>`.
The two `global.image.*` keys are what an air-gapped or mirrored install
repoints; Helm merges `global` into subcharts, so an umbrella chart sets them
once for every mcpg chart underneath it.

| Parameter | Description | Default |
|-----------|-------------|---------|
| `global.image.registry` | Registry host for first-party images | unset (helper default `ghcr.io`) |
| `global.image.repositoryPrefix` | Registry namespace + path the image name is joined onto | `mcpg-dev` |
| `image.repository` | Container image NAME. A value containing a `/` is treated as an already-qualified repository and the prefix is not prepended. | `mcpg` |
| `image.registry` | Per-chart registry host; overrides `global.image.registry` | unset |
| `image.tag` | Container image tag | `""` (uses `.Chart.AppVersion`) |
| `image.pullPolicy` | Image pull policy | `IfNotPresent` |
| `imagePullSecrets` | Image pull secrets | `[]` |

Setting `global.image.registry` also moves the bundled NATS images: the nats
subchart reads that same key as its own registry override. The bundled Redis
and PostgreSQL subcharts use `global.imageRegistry` instead and are unaffected.
`global.image.repositoryPrefix` is read only by mcpg's own helpers, so it never
touches a third-party image.

### Deployment

| Parameter | Description | Default |
|-----------|-------------|---------|
| `replicaCount` | Number of replicas — more than one requires a coordination backend (the render fails without one; see [Multi-Instance](#multi-instance)) | `1` |
| `nameOverride` | Override chart name | `""` |
| `fullnameOverride` | Override full release name | `""` |
| `terminationGracePeriodSeconds` | Pod termination grace period | `30` |
| `priorityClassName` | Pod priority class | `""` |

### Service Account

| Parameter | Description | Default |
|-----------|-------------|---------|
| `serviceAccount.create` | Create ServiceAccount | `true` |
| `serviceAccount.annotations` | ServiceAccount annotations | `{}` |
| `serviceAccount.name` | ServiceAccount name | `""` (generated) |
| `serviceAccount.automountServiceAccountToken` | Automount token | `false` |

### Service

| Parameter | Description | Default |
|-----------|-------------|---------|
| `service.type` | Service type | `ClusterIP` |
| `service.port` | Service port | `8787` |
| `service.nodePort` | NodePort (when type=NodePort) | `""` |
| `service.annotations` | Service annotations | `{}` |

### Ingress

| Parameter | Description | Default |
|-----------|-------------|---------|
| `ingress.enabled` | Enable Ingress | `false` |
| `ingress.className` | Ingress class | `""` |
| `ingress.annotations` | Ingress annotations | `{}` |
| `ingress.hosts` | Ingress hosts/paths | `[{host: mcpg.example.com, paths: [{path: /, pathType: Prefix}]}]` |
| `ingress.tls` | TLS configuration | `[]` |

### Autoscaling

| Parameter | Description | Default |
|-----------|-------------|---------|
| `autoscaling.enabled` | Enable HPA — counts as multi-instance, so it requires a coordination backend (see [Multi-Instance](#multi-instance)) | `false` |
| `autoscaling.minReplicas` | Minimum replicas | `2` |
| `autoscaling.maxReplicas` | Maximum replicas | `10` |
| `autoscaling.targetCPUUtilizationPercentage` | CPU target | `70` |
| `autoscaling.targetMemoryUtilizationPercentage` | Memory target | `80` |
| `autoscaling.customMetrics` | Custom HPA metrics | `[]` |
| `autoscaling.behavior` | HPA scale up/down behavior | `{}` |

### Pod Disruption Budget

| Parameter | Description | Default |
|-----------|-------------|---------|
| `podDisruptionBudget.enabled` | Enable PDB | `false` |
| `podDisruptionBudget.minAvailable` | Minimum available pods | `1` |
| `podDisruptionBudget.maxUnavailable` | Maximum unavailable pods | `""` |

### Security

| Parameter | Description | Default |
|-----------|-------------|---------|
| `podSecurityContext.runAsNonRoot` | Run as non-root | `true` |
| `podSecurityContext.runAsUser` | UID | `65534` |
| `podSecurityContext.fsGroup` | fsGroup | `65534` |
| `podSecurityContext.seccompProfile.type` | Seccomp profile | `RuntimeDefault` |
| `securityContext.readOnlyRootFilesystem` | Read-only root FS | `true` |
| `securityContext.allowPrivilegeEscalation` | Privilege escalation | `false` |
| `securityContext.capabilities.drop` | Dropped capabilities | `[ALL]` |

### Resources

| Parameter | Description | Default |
|-----------|-------------|---------|
| `resources.requests.cpu` | CPU request | `100m` |
| `resources.requests.memory` | Memory request | `128Mi` |
| `resources.limits.cpu` | CPU limit | `2` |
| `resources.limits.memory` | Memory limit | `512Mi` |

### Probes

| Parameter | Description | Default |
|-----------|-------------|---------|
| `livenessProbe.httpGet.path` | Liveness path | `/health` |
| `readinessProbe.httpGet.path` | Readiness path | `/ready` |
| `startupProbe.httpGet.path` | Startup path | `/health` |
| `startupProbe.failureThreshold` | Startup attempts | `12` |

### Scheduling

| Parameter | Description | Default |
|-----------|-------------|---------|
| `nodeSelector` | Node selector labels | `{}` |
| `tolerations` | Pod tolerations | `[]` |
| `affinity` | Pod affinity rules | `{}` |
| `topologySpreadConstraints` | Topology spread | `[]` |
| `podDnsConfig` | Pod DNS settings (core/v1 PodDNSConfig), e.g. `options: [{name: ndots, value: "1"}]` | `{}` |

### Network Policy

| Parameter | Description | Default |
|-----------|-------------|---------|
| `networkPolicy.enabled` | Enable NetworkPolicy | `false` |
| `networkPolicy.ingressFrom` | Ingress sources | `[]` |
| `networkPolicy.egressTo` | Egress destinations | `[]` |
| `networkPolicy.additionalEgressRules` | Extra egress rules | `[]` |

When a bundled NATS or Redis subchart is enabled, the NetworkPolicy automatically allows egress to their pods. It opens nothing to the plugin registry: with a cluster coordinator configured, add an `additionalEgressRules` entry that lets the pods reach the registry over HTTPS (TCP 443).

### Monitoring

| Parameter | Description | Default |
|-----------|-------------|---------|
| `metrics.enabled` | Enable Prometheus metrics | `false` |
| `metrics.serviceMonitor.enabled` | Create ServiceMonitor. `/metrics` answers 503 until a `plugins[]` entry loads the `prometheus` sink, which the image does not carry | `false` |
| `metrics.serviceMonitor.interval` | Scrape interval | `30s` |
| `metrics.serviceMonitor.labels` | Extra labels | `{}` |
| `metrics.prometheusRule.enabled` | Create PrometheusRule | `false` |
| `metrics.prometheusRule.rules` | Alert rules | `[]` |

### TLS

| Parameter | Description | Default |
|-----------|-------------|---------|
| `tls.enabled` | Enable gateway-level TLS | `false` |
| `tls.existingSecret` | Existing TLS Secret name | `""` |
| `tls.minVersion` | Minimum TLS version | `"1.2"` |
| `tls.certBase64` | Inline cert (base64) | `""` |
| `tls.keyBase64` | Inline key (base64) | `""` |

### Persistence

| Parameter | Description | Default |
|-----------|-------------|---------|
| `persistence.enabled` | Back `/var/lib/mcpg` with a PVC instead of an `emptyDir`. That directory is the gateway's working directory and its one writable data path: the default audit log (`./mcpg-audit.log`, never rotated) and a single-node gateway's sealed sign-in store land there, and without a PVC they end with the pod | `false` |
| `persistence.storageClassName` | Storage class | `""` |
| `persistence.accessModes` | Access modes | `[ReadWriteOnce]` |
| `persistence.size` | Volume size | `1Gi` |
| `persistence.existingClaim` | Existing PVC name | `""` |

### NATS (Bundled Subchart)

| Parameter | Description | Default |
|-----------|-------------|---------|
| `nats.enabled` | Deploy bundled NATS | `false` |
| `nats.config.jetstream.enabled` | Enable JetStream | `true` |
| `nats.config.jetstream.memoryStore.maxSize` | JetStream memory | `256Mi` |
| `nats.config.jetstream.fileStore.maxSize` | JetStream disk | `1Gi` |

All [nats-io/nats](https://github.com/nats-io/k8s/tree/main/helm/charts/nats) chart values are accepted under the `nats` key.

### Redis (Bundled Subchart)

| Parameter | Description | Default |
|-----------|-------------|---------|
| `redis.enabled` | Deploy bundled Redis | `false` |
| `redis.architecture` | Redis architecture | `standalone` |
| `redis.auth.enabled` | Enable Redis auth | `false` |
| `redis.master.persistence.enabled` | Enable persistence | `true` |
| `redis.master.persistence.size` | PVC size | `1Gi` |

All [bitnami/redis](https://github.com/bitnami/charts/tree/main/bitnami/redis) chart values are accepted under the `redis` key.

### External NATS

| Parameter | Description | Default |
|-----------|-------------|---------|
| `externalNats.enabled` | Use external NATS | `false` |
| `externalNats.url` | NATS URL | `"nats://nats.example.com:4222"` |
| `externalNats.credentialsPath` | Credentials file path | `""` |
| `externalNats.kvBucket` | KV bucket name | `"mcpg_sessions"` |
| `externalNats.kvKeyPrefix` | KV key prefix | `"mcpg"` |

### External Redis

| Parameter | Description | Default |
|-----------|-------------|---------|
| `externalRedis.enabled` | Use external Redis | `false` |
| `externalRedis.url` | Redis URL | `"redis://redis.example.com:6379"` |
| `externalRedis.keyPrefix` | Key prefix | `"mcpg"` |
| `externalRedis.poolSize` | Connection pool size | `4` |
| `externalRedis.existingSecret` | Secret with Redis password | `""` |
| `externalRedis.existingSecretKey` | Key in the Secret | `"redis-password"` |

### Cluster Backend (Phase 6c-10)

The chart auto-renders `cluster:` from `nats.enabled` / `redis.enabled` /
`externalNats.enabled` / `externalRedis.enabled`. Operators wanting custom
cluster.kind / TLS / replicas / etc. set `extraConfig.cluster:` — that
merges last and wins.

A custom block owns all of its fields, state encryption included: the
gateway refuses a clustered boot unless the block sets
`state_encryption_key_env` (deliver the named env var via `extraEnv`) or
`allow_plaintext_state: true`.

| Parameter | Description | Default |
|-----------|-------------|---------|
| `cluster.insecureTransport` | Permit a plaintext (non-TLS) coordinator transport | `false` |
| `cluster.stateEncryption.existingSecret` | Existing Secret with the state-encryption key — URL-safe base64 decoding to 32 bytes. Empty = the chart creates `<fullname>-cluster-state` with a generated key (pin a Secret for template-only pipelines) | `""` |
| `cluster.stateEncryption.secretKey` | Key within the state-encryption Secret | `"state-key"` |

The pre-6c-10 `storeBackend.{sessionStore,pipelineStore,taskStore}` knobs
are gone — per-capability redis / nats overrides are no longer accepted
in-gateway. Operators wanting an in-process override (memory / file) set
it under `extraConfig.{sessions,pipelines,tasks,subscriptions,delivery,
cancellation}`.

### Extensions

| Parameter | Description | Default |
|-----------|-------------|---------|
| `extraEnv` | Extra environment variables | `[]` |
| `extraEnvFrom` | Extra env from ConfigMap/Secret | `[]` |
| `extraVolumeMounts` | Extra volume mounts | `[]` |
| `extraVolumes` | Extra volumes | `[]` |
| `initContainers` | Init containers | `[]` |
| `sidecars` | Sidecar containers | `[]` |
| `extraConfig` | Extra config merged into config.yaml | `{}` |

---

## Examples

### Production HA with NATS, Ingress, and Monitoring

```yaml
replicaCount: 3

nats:
  enabled: true

autoscaling:
  enabled: true
  minReplicas: 3
  maxReplicas: 20
  targetCPUUtilizationPercentage: 60

podDisruptionBudget:
  enabled: true
  minAvailable: 2

ingress:
  enabled: true
  className: nginx
  annotations:
    nginx.ingress.kubernetes.io/proxy-read-timeout: "3600"
    nginx.ingress.kubernetes.io/proxy-send-timeout: "3600"
    nginx.ingress.kubernetes.io/proxy-buffering: "off"
    cert-manager.io/cluster-issuer: letsencrypt-prod
  hosts:
    - host: mcp.example.com
      paths:
        - path: /
          pathType: Prefix
  tls:
    - secretName: mcpg-tls
      hosts:
        - mcp.example.com

metrics:
  enabled: true
  serviceMonitor:
    enabled: true
    interval: 15s
  prometheusRule:
    enabled: true
    rules:
      - alert: McpgHighErrorRate
        expr: rate(mcpg_binding_executions_total{outcome="error"}[5m]) > 0.1
        for: 5m
        labels:
          severity: warning
        annotations:
          summary: "MCPG error rate above 10%"
      - alert: McpgDown
        expr: up{job="mcpg"} == 0
        for: 1m
        labels:
          severity: critical
        annotations:
          summary: "MCPG instance is down"

networkPolicy:
  enabled: true
  ingressFrom:
    - namespaceSelector:
        matchLabels:
          name: ingress-nginx

topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: topology.kubernetes.io/zone
    whenUnsatisfiable: DoNotSchedule
    labelSelector:
      matchLabels:
        app.kubernetes.io/name: mcpg

resources:
  requests:
    cpu: 250m
    memory: 256Mi
  limits:
    cpu: "4"
    memory: 1Gi

config:
  gateway:
    server:
      bind_address: "0.0.0.0:8787"
      session_idle_timeout_ms: 1_800_000
  observability:
    enabled: true
    logs:
      enabled: true
      level: info
      sinks:
        - kind: stderr
          config:
            format: json
    metrics:
      enabled: true
      sinks:
        - kind: dev.mcpg.observability.prometheus   # needs its plugins[] row
          config:
            path: /metrics
    traces:
      enabled: true
      service_name: mcpg
      propagate_context: true
      sinks:
        - kind: otlp
          config:
            url: "http://otel-collector.monitoring:4317"
  governance:
    policy:
      tool_access:
        default_minimum_trust: verified
    access:
      oidc_oauth:
        token_source:
          kind: authorization_bearer
        providers:
          - issuer: "https://login.example.com/"
            audiences: ["mcpg"]
            verification:
              kind: oidc_jwks
              allowed_algs: ["RS256"]
```

### Minimal Development Setup

```yaml
replicaCount: 1

config:
  gateway:
    server:
      bind_address: "0.0.0.0:8787"
  observability:
    enabled: true
    logs:
      enabled: true
      level: debug
      sinks:
        - kind: stderr
          config:
            format: pretty
  governance:
    policy:
      tool_access:
        # Development only: every binding without a floor of its own
        # admits anonymous callers.
        default_minimum_trust: unauthenticated
  plugins:
    - id: dev.mcpg.backend.mock
      class: backend
      source:
        oci: "ghcr.io/mcpg-dev/plugins/backend-mock"
  mcp:
    capabilities:
      tools:
        - name: dev.echo
          description: Echo fixture for testing
          backend:
            kind: mock
            response:
              status: ok
              message: "Hello from MCPG"
```

---

## Architecture

```
                        ┌──────────────────────────────────────┐
                        │           Kubernetes Cluster          │
                        │                                      │
  Ingress ──────────────┤──→  Service ──→  Deployment (N pods) │
                        │         │                            │
                        │         │    ┌───── ConfigMap ─────┐ │
                        │         │    │   config.yaml       │ │
                        │         │    └─────────────────────┘ │
                        │         │                            │
                        │         ▼                            │
                        │    ┌─────────┐    ┌──────────────┐  │
                        │    │  mcpg   │◄──►│ NATS / Redis │  │
                        │    │ gateway │    │  (state +    │  │
                        │    │         │    │  delivery)   │  │
                        │    └─────────┘    └──────────────┘  │
                        │         │                            │
                        │    ServiceMonitor ──→ Prometheus     │
                        └──────────────────────────────────────┘
```
