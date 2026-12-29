# mcpg-control-plane

Helm chart that deploys the [MCPG Control Plane](https://mcpg.dev/docs/cloud/)
(binary `mcpg-cp`, image `mcpg-control-plane-server`) into Kubernetes — operator UI, gRPC agent
contract for gateways, audit ledger, mTLS PKI, OIDC PKCE login.

This chart pairs with:
- [`mcpg-operator`](../mcpg-operator/) — manages
  `MCPGGateway` / `MCPGPlugin` / `MCPGPluginSet` CRDs.
- [`mcpg`](../mcpg/) — the gateway itself; gateways register
  with this CP via the gRPC contract on port 7844.

## TL;DR

The chart is published to `oci://ghcr.io/mcpg-dev/charts/mcpg-control-plane`.
The charts are release candidates (`0.1.0-rc.N`), so always pass `--version`:

<!-- install-test -->
```bash
helm install cp oci://ghcr.io/mcpg-dev/charts/mcpg-control-plane --version <chart-version>
```

```bash
kubectl port-forward svc/cp-mcpg-control-plane 7843:7843
open http://localhost:7843
```

This is an installation to try the control plane: one replica, SQLite on an
`emptyDir` that goes with the pod, and no sign-in. Without a sign-in every
request is a platform admin. The HTTP listener therefore binds `127.0.0.1` in
the pod, and only `kubectl port-forward` reaches it. Gateways reach the gRPC
port through the Service as usual.

The [`mcpg-operator`](../mcpg-operator/) chart is a separate installation with
its own `--version` and its own requirements; see its README.

## First production step: a sign-in and a database

Register a client at your identity provider with the redirect URI
`https://cp.example.com/auth/callback`, and put its secret in the cluster:

```bash
kubectl create secret generic cp-oidc --from-literal=client_secret='<client-secret>'

helm install cp oci://ghcr.io/mcpg-dev/charts/mcpg-control-plane --version <chart-version> \
  --set cp.externalUrl=https://cp.example.com \
  --set auth.mode=oidc \
  --set auth.oidc.issuer=https://login.example.com \
  --set auth.oidc.clientId=mcpg-cp \
  --set auth.oidc.existingSecret=cp-oidc \
  --set postgresql.enabled=true \
  --set ingress.enabled=true \
  --set 'ingress.hosts[0].host=cp.example.com' \
  --set 'ingress.hosts[0].paths[0].path=/' \
  --set 'ingress.hosts[0].paths[0].pathType=Prefix' \
  --set 'ingress.tls[0].hosts[0]=cp.example.com' \
  --set 'ingress.tls[0].secretName=cp-tls'
```

`cp-tls` is a TLS Secret for the host. With a sign-in the HTTP listener binds
the pod address, so the Service and the Ingress reach it.

To try the bundled Postgres without a sign-in:

<!-- install-test -->
```bash
helm install cp oci://ghcr.io/mcpg-dev/charts/mcpg-control-plane --version <chart-version> \
  --set postgresql.enabled=true
```

## Production checklist

- [ ] **Persistence** — `--set persistence.enabled=true` for SQLite,
      OR `--set postgresql.enabled=true` to run on Bitnami's
      Postgres sub-chart, OR `--set externalDatabase.enabled=true`
      for an existing managed Postgres (see
      [The second database role](#the-second-database-role)).
- [ ] **Auth** — `--set auth.mode=oidc` plus
      `auth.oidc.{issuer,clientId,clientSecret}`. The chart refuses an
      Ingress or a ServiceMonitor without it.
- [ ] **Ingress** — `--set ingress.enabled=true` with TLS at the
      ingress; the cp-server itself runs HTTP-only, by design.
- [ ] **gRPC TLS** — `--set cp.grpcTls=true` so gateway agents
      negotiate TLS on port 7844. The CP mints its own CA at
      first boot; agents fetch it via `/v1/ca-cert.pem`.
- [ ] **License** (paid self-host only) — `license.secretRef`. Skip for
      OSS/community installs.

## Offline license (self-host enterprise)

A paid self-host install activates by mounting the license JWT MCPG
issued it (no cloud round-trip):

```bash
kubectl create secret generic mcpg-license --from-file=license.jwt=acme.lic

helm upgrade cp oci://ghcr.io/mcpg-dev/charts/mcpg-control-plane --version <chart-version> \
  --reset-then-reuse-values --set license.secretRef=mcpg-license
```

The chart mounts the Secret read-only and sets `MCPG_CP_LICENSE_FILE`.
No key is configured: the CP verifies the token against the MCPG issuer
keys built into it at **every boot** and installs it for the org named by
the license's `tenant_slug` (creating the org when absent; a license
issued with `--tenant-slug default` licenses the bootstrap org of a
single-tenant install). Verification is fail-closed: a malformed,
tampered, or untrusted license **refuses boot** instead of silently
running community. An expired license warns from 30 days before expiry,
keeps its plan for 14 days after, and then the CP runs the community tier
— expiry never refuses boot. Rotation/renewal is restart-driven — update
the Secret and restart the Deployment
(`kubectl rollout restart deploy/<name>`). No verification key is
configured: the CP trusts only the MCPG issuer keys built into it.

## Database modes

| `cp.dbUrl` | `postgresql.enabled` | `externalDatabase.enabled` | Resulting URL                                                        |
|---|---|---|---|
| set        | —     | —     | the explicit value                                                   |
| empty      | true  | —     | `postgresql://<user>:$(MCPG_CP_DB_PASSWORD)@<release>-postgresql:5432/<db>` |
| empty      | false | true  | same shape when `existingSecret` is set; password-less otherwise     |
| empty      | false | false | `sqlite:///var/lib/mcpg-cp/state.db?mode=rwc`                        |

The Postgres password is delivered as the `MCPG_CP_DB_PASSWORD` env var
(sourced from the relevant Kubernetes Secret, declared before the DSN) and
spliced into `MCPG_CP_DB_URL` by Kubernetes dependent-env expansion — the
binary only ever reads the complete DSN. Passwords containing `$(`, `)` or
characters needing URL-encoding should be delivered via a full `cp.dbUrl`
instead.

### The second database role

The tables have row-level security per organization. When the main role is a
normal owner of the tables, a few reads that cross organizations (the use of an
enrollment token, the lookup at a sign-in) need a second role with `BYPASSRLS`.
Without it the log says `RLS MISCONFIG`, and enrollment and sign-in fail.

- **`postgresql.enabled=true`:** the chart makes the role `mcpg_bg` when the
  database starts for the first time, and sets `MCPG_CP_BG_DB_URL`.
- **`externalDatabase` or `cp.dbUrl`:** make the role and pass its URL:

  ```sql
  CREATE ROLE mcpg_bg LOGIN NOSUPERUSER BYPASSRLS PASSWORD '<password>';
  GRANT <main role> TO mcpg_bg;
  ```

  ```yaml
  extraEnv:
    - name: MCPG_CP_BG_DB_URL
      valueFrom:
        secretKeyRef: { name: cp-bg-db, key: url }
  ```

A release with `postgresql.enabled=true` from a chart before `0.1.0-rc.42` has
a database without `mcpg_bg`, and the first-start scripts do not run again.
Before the upgrade, run the two SQL lines as the user `postgres` in that
database, with the password of the main role (the key `password` of the Secret
`<release>-postgresql`).

## Values reference

See [`values.yaml`](./values.yaml) for the full set; the most
common knobs are:

| Path                    | Default                             | Purpose                                                       |
|---|---|---|
| `replicaCount`          | `1`                                 | Replicas. `> 1` requires a shared Postgres (render-guarded); see [Multi-replica (HA)](#multi-replica-ha). |
| `cp.assumeExternalDbUrl`| `false`                             | Declare an envFrom-delivered Postgres DSN so `replicaCount > 1` passes the sqlite render guard. |
| `podDisruptionBudget.*` | `enabled: true`, `minAvailable: 1`  | PDB, emitted only when `replicaCount > 1`.                    |
| `serviceMonitor.enabled`| `false`                             | Scrape `/metrics` on the http port (prometheus-operator CRDs required). |
| `prometheusRule.enabled`| `false`                             | Default CP alert pack (target down/absent, 5xx ratio, license-refresh failures). |
| `grafanaDashboard.enabled` | `false`                          | Grafana dashboard ConfigMap (`grafana_dashboard: "1"` sidecar label). |
| `image.tag`             | chart `appVersion`                  | Pin to a specific cp-server build.                            |
| `image.repository`      | `mcpg-control-plane-server`         | Image NAME, joined onto `global.image.repositoryPrefix`. A value containing a `/` is used as an already-qualified repository. |
| `global.image.*`        | `registry` (host, defaults `ghcr.io`) + `repositoryPrefix` (`mcpg-dev`) | Resolve to `ghcr.io/mcpg-dev/mcpg-control-plane-server:<appVersion>`. Repoint both for a mirrored install; Helm merges `global` down from an umbrella chart. |
| `cp.externalUrl`        | `http://localhost:7843`             | Used in enrollment URLs and OIDC redirect URI.                |
| `cp.grpcTls`            | `false`                             | Turn on gRPC TLS (agent ↔ CP).                                |
| `cp.grpcMtls`           | `false`                             | Require client certs on gRPC. Implies `grpcTls`.              |
| `auth.mode`             | `none`                              | `none` / `oidc` / `mock`. With `none` and `mock` the HTTP listener binds `127.0.0.1` in the pod. |
| `cp.allowUnauthenticatedExposure` | `false`                   | Put the HTTP listener on the pod address without a sign-in. Everybody who reaches the Service is then a platform admin. |
| `auth.oidc.*`           | unset                               | OIDC issuer, client id, client secret (Secret-injected).      |
| `license.secretRef`     | unset                               | Existing Secret with the offline license JWT (self-host enterprise). |
| `persistence.enabled`   | `false`                             | PVC for SQLite when no Postgres is configured.                |
| `ingress.enabled`       | `false`                             | Standard Ingress for the HTTP UI.                             |
| `postgresql.enabled`    | `false`                             | Bundle Bitnami Postgres sub-chart.                            |
| `externalDatabase.*`    | unset                               | Point at your own Postgres instead.                           |
| `cp.kubeProvider.enabled` | `false`                           | Watch MCPGGateway CRDs as the inventory source. Image must be built with `--features kube-provider`. |
| `cp.kubeProvider.namespace` | `""`                            | Empty ⇒ cluster-wide; set to a single namespace for per-tenant CPs. |

## Multi-replica (HA)

Multi-replica is a **Postgres-only** configuration. The replica-shared
secrets live in the database — the cookie signing key and the CP CA in
the `cluster_secrets` table, tenant payload DEKs in
`tenant_payload_keys` (all envelope-encrypted at rest) — and the
periodic janitors coordinate through `leader_leases`, so N replicas on
one shared Postgres serve interchangeable sessions and agent mTLS.
SQLite is pod-local and single-writer: the chart **fails to render**
`replicaCount > 1` unless one of `cp.dbUrl` (postgres://…),
`postgresql.enabled`, or `externalDatabase.enabled` is set.

```bash
helm upgrade cp oci://ghcr.io/mcpg-dev/charts/mcpg-control-plane --version <chart-version> \
  --reset-then-reuse-values \
  --set replicaCount=3 \
  --set externalDatabase.enabled=true \
  --set externalDatabase.host=pg.internal \
  --set externalDatabase.existingSecret=cp-db
```

On the Postgres path the Deployment rolls with `RollingUpdate`
(`maxUnavailable: 0`, `maxSurge: 1`) and a PodDisruptionBudget
(`minAvailable: 1`) is emitted, so upgrades and node drains keep at
least one replica serving. The sqlite path keeps `Recreate` — two
writers must never share the state PVC.

When the Postgres DSN is delivered out-of-band via
`extraEnv`/`extraEnvFrom` (the managed pattern that keeps credentials
out of rendered manifests), the chart cannot detect it at render time —
set `cp.assumeExternalDbUrl=true` to pass the guard:

```bash
helm upgrade cp oci://ghcr.io/mcpg-dev/charts/mcpg-control-plane --version <chart-version> \
  --reset-then-reuse-values \
  --set replicaCount=2 \
  --set cp.assumeExternalDbUrl=true \
  --set 'extraEnvFrom[0].secretRef.name=cp-db-env'   # provides MCPG_CP_DB_URL
```

`extraEnvGroups` carries the same entries as named groups, for a values
file that is layered on top: a group is dropped with `<group>: null`,
where a list would have to be restated whole.

Load-balance both `:7843` (HTTP) and `:7844` (gRPC); agents pin their
channel to whichever replica their TCP connection landed on, and
cross-replica config pushes route through the database.

## Observability pack

Three flag-gated, off-by-default resources (they need the
prometheus-operator CRDs / a Grafana sidecar, and a cp-server build
that serves the global `/metrics` endpoint):

- `serviceMonitor.enabled=true` — scrapes `/metrics` on the http port
  (plain HTTP; TLS terminates at the ingress).
- `prometheusRule.enabled=true` — alert pack: target down / target
  absent, HTTP 5xx ratio (`prometheusRule.thresholds.http5xxRatio`,
  default 5%), and license-refresh failures.
- `grafanaDashboard.enabled=true` — dashboard ConfigMap (label
  `grafana_dashboard: "1"`): requests by route class, 5xx ratio,
  license-refresh outcomes, enrollments, publishes.

## Federation

Federation login (`mcpg cloud login`, license JWTs from
`auth.mcpg.dev`) lives outside this chart — see
<https://mcpg.dev/docs/cloud/licensing>.

## Licence

This chart and the control-plane image are Business Source License 1.1
(`LICENSE`): free for production use in your own organization, and free
for every non-production use. See <https://mcpg.dev/license>.
