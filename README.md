# kube-agent-substrate

Helm charts that install the [Agent Substrate](https://github.com/agent-substrate/substrate) v1.1.0 control plane on a Kubernetes cluster and run actors on it. An actor is a sandboxed process that Substrate can suspend to a snapshot and resume later.

## Charts

| Chart | What it does |
|---|---|
| `substrate-install` | Installs or upgrades the control plane. A Job runs `ate-setup` from a pinned install image. |
| `substrate-workers` | Runs one WorkerPool: the gVisor worker pods that run actors. |
| `substrate-actor` | Defines actors from a list in values: image by digest, environment, resources and egress rules. |
| `substrate-registration` | Registers the actors of `substrate-actor` in the control plane. A Job runs `kubectl-ate` from a pinned registration image. |

## Where it runs

The charts use plain Kubernetes objects. They do not depend on one cloud or distribution. These facts limit where they run:

- Storage has two profiles: `aws` (Amazon S3 with the IAM role of the node) and `s3-compatible` (any S3 API store with static keys). There is no Google Cloud Storage or Azure Blob profile.
- The cluster must serve the Pod Certificate and ClusterTrustBundle APIs. If you cannot set API server feature gates, as on most managed clusters, your Kubernetes version must serve them by default.
- The install always removes the settings of `atelet` for an image credential provider (patch `10-atelet-no-credential-provider`). An actor image that needs a credential provider on the node, such as a private Amazon ECR repository, is therefore not expected to pull. This is not verified.
- Only the gVisor sandbox class is installed. microVMs are not supported.

What was verified, and where:

| Platform | What ran | How often |
|---|---|---|
| kind, Kubernetes 1.37, one node | The full lifecycle with the `s3-compatible` profile and RustFS (see [Integration test](#integration-test)) | CI, on every pull request |
| Self-managed RKE2, Kubernetes 1.37, SELinux enforcing, RustFS | Install, workers, one actor with suspend, resume and a restore from RustFS | One manual run |
| `aws` profile | Render tests, and the storage patch applied to the real release manifests (`make test-image`) | CI |

Not verified: an install on Amazon EKS or any AWS cluster, Google GKE, Azure AKS, several nodes, `arm64` nodes, Kubernetes 1.36, observability on a real cluster, and the private CA of the egress gateway on a live cluster.

## Requirements

- Kubernetes 1.36 or later. Only 1.37 was verified.
- The Pod Certificate and ClusterTrustBundle APIs.
- A default StorageClass for the bundled Postgres, or a class in `config.ateapi.postgres.storageClass` of `substrate-install`.
- The `privileged` Pod Security level on the control plane namespace `ate-system` and on each worker pool namespace. The install chart creates `ate-system` with this level by default. You must create each worker pool namespace.
- The stub of the GKE `PodMonitoring` CRD, on any cluster without the GKE operator. Set `podMonitoringCrdStub: true` in the values of `substrate-install`.
- An S3 bucket, or a bucket in an S3-compatible store.
- One CPU model for each worker pool (see [One CPU model for each pool](#one-cpu-model-for-each-pool)).
- trust-manager, only if you use it to build the CA bundle ConfigMap (see [Trust a private CA on the egress gateway](#trust-a-private-ca-on-the-egress-gateway)).

[docs/cluster-requirements.md](docs/cluster-requirements.md) lists each requirement with a command that verifies it.

## Quick start

Use the files in `examples/onprem/` as a start. They hold values for a small cluster with SELinux nodes and an S3-compatible store. Replace every placeholder value.

The charts deploy no object store. Bring your own S3 bucket or S3-compatible store, and set `storage.s3Compatible.endpoint` to it. The example expects RustFS at `http://rustfs.rustfs.svc:9000`. For a reference, `tests/integration/rustfs.yaml` deploys RustFS for the test, in the namespace `ate-system`.

If you start from `charts/substrate-install/ci/aws-values.yaml`, add these keys to it. The values come from `tests/integration/install-values.yaml`:

```yaml
config:
  preview: PerTemplateSnapshotLocation
  atenet:
    egress:
      credentialProvider: '{"enabled":false}'
  ateapi:
    authz:
      bootstrapOwners: system:serviceaccount:ate-system:substrate-operator
```

`ate-setup` needs `credentialProvider`, and the registration Job needs the other two (see [Register actors](#register-actors)).

The install chart creates the control plane namespace `ate-system` with the `privileged` Pod Security level (`createNamespace: true`). The S3 keys of an existing Secret must be in `ate-system` before the install. In that case, you create the namespace yourself and set `createNamespace: false`, as `examples/onprem/install-values.yaml` does. Helm cannot adopt a namespace that already exists, so an install with `createNamespace: true` into an existing `ate-system` fails. Argo CD can adopt it.

1. Verify the requirements with [docs/cluster-requirements.md](docs/cluster-requirements.md).
2. Create the snapshot bucket.
3. If the S3 keys come from an existing Secret, create the namespace `ate-system` with the label `pod-security.kubernetes.io/enforce=privileged`.
4. If the S3 keys come from an existing Secret, create the Secret in `ate-system`.
5. If you did step 3, set `createNamespace: false` in the install values.
6. Set `image.digest` in the install values (see [Images](#images)).
7. Run `helm upgrade --install substrate-install charts/substrate-install -n substrate-system --create-namespace -f install-values.yaml --wait --wait-for-jobs --timeout 20m`.
8. Label the worker nodes so that they match `pool.nodeSelector`. For the example, run `kubectl label node <node> worker-cpu-model=fixed`.
9. Label the namespace of the registration release: `kubectl label namespace substrate-system ate.dev/api-access=true`.
10. Create the worker pool namespace with the label `pod-security.kubernetes.io/enforce=privileged`.
11. Run `helm upgrade --install substrate-workers charts/substrate-workers -n <pool namespace> -f workers-values.yaml --set workers.replicas=0`.
12. Wait a few seconds, so that the SELinux admission policy is active.
13. Run `helm upgrade --install substrate-workers charts/substrate-workers -n <pool namespace> -f workers-values.yaml`.
14. Run `helm upgrade --install operator-substrate-registration charts/substrate-registration -n ate-system -f operator-values.yaml --set image.digest=<digest> --wait --wait-for-jobs --timeout 15m`.
15. Run `helm upgrade --install substrate-actor charts/substrate-actor -n substrate-system -f actors-values.yaml`.
16. Run `helm upgrade --install substrate-registration charts/substrate-registration -n substrate-system -f actors-values.yaml --set image.digest=<digest> --wait --wait-for-jobs --timeout 15m`.

If SELinux is off in the workers values, you can skip steps 11 and 12. With the `aws` profile or an ExternalSecret, skip steps 3 to 5 and keep `createNamespace: true`. The chart then creates `ate-system`.

The `substrate-actor` and `substrate-registration` releases must be in the same namespace, because the Job reads the ConfigMaps of the actors. You can also sync each chart with Argo CD. The charts carry sync waves and hooks for it.

## Install the control plane

The `substrate-install` chart runs one Job that installs the release in `substrate.version` (default `v1.1.0`).

### Values that matter

| Value | Default | Meaning |
|---|---|---|
| `image.digest` | all zeros | Digest of the install image. The all-zero digest never pulls, so the pod fails with an image pull error. |
| `storage.profile` | `aws` | `aws` or `s3-compatible`. Any other value fails the render. |
| `storage.bucket`, `storage.region` | `example-snapshots`, `us-east-1` | The snapshot bucket and its region. |
| `config` | see `values.yaml` | The body of the upstream `SubstrateInstall` document. |
| `env` | `[]` | Environment of `ate-setup`. Use a `secretKeyRef` for secrets, such as `ATE_API_POSTGRES_READ_WRITE_CONNECTION_STRING`. |
| `postgres.*` | upstream numbers | Size of the bundled Postgres (see [Postgres sizing](#postgres-sizing)). |
| `selinux.*` | off | SELinux type of the `atelet` pods (see [SELinux](#selinux)). |
| `atelet.snapshotDetachDelay` | `""` | How long a suspended actor keeps its snapshot on the node (see [Snapshot detach delay](#snapshot-detach-delay)). |
| `config.atenet.egress.upstreamCABundleConfigMap` | unset | The ConfigMap in `ate-system`, as `NAME` or `NAME/KEY`, that holds the roots of the egress gateway (see [Trust a private CA on the egress gateway](#trust-a-private-ca-on-the-egress-gateway)). |
| `otlp.endpoint`, `otlp.enabled` | `""`, `true` | Where the OTLP telemetry goes, or no OTLP export (see [OTLP export](#otlp-export)). |
| `createNamespace` | `true` | Renders the namespace `ate-system` with the `privileged` Pod Security level. Set it to `false` if you create the namespace yourself. |
| `rbac.clusterRole` | `cluster-admin` | The role of the Job. The install creates cluster roles, and an account can only grant what it holds. |
| `backoffLimit` | `2` | Retries of the Job |
| `activeDeadlineSeconds` | `1800` | The Job stops after this time. |
| `resources`, `nodeSelector`, `tolerations` | see `values.yaml` | The pod of the Job |

The control plane namespace must be `ate-system`, because `ate-setup` refuses another one. The schemas allow only `ate-system` in `config.namespace` of `substrate-install`, `substrate.namespace` of `substrate-registration`, and `observability.controlPlaneNamespace` of `substrate-workers`.

The chart sets some parts of the document, and a value cannot change them. These parts are `apiVersion`, `kind`, `images`, `sandboxClasses`, `context`, `gcp.projectID`, `storage.transferGSAName` and `storage.bucketName`. The chart also sets `storage.snapshotLocation`, but you can change it within the bucket (see [Storage profiles](#storage-profiles)). `ate-setup` treats a cluster that is not kind as GCS and needs a project and a transfer account. S3 uses neither, so the chart sets both to `unused-placeholder`.

`ate-setup` needs a credential provider setting for egress. Set `config.atenet.egress.credentialProvider` to `{"name":"k8s.io"}` for the bundled Secrets provider. Set it to `{"enabled":false}` to turn off credential injection. The `ci/` values files do not set it.

### How the Job works

1. The `seed` init container copies the release checkout from the image to a writable volume.
2. The `patch` init container adds each patch to the kustomization of that copy.
3. The `patch-postgres` init container writes the Postgres sizing over the Postgres manifest.
4. If `otlp.endpoint` is set or `otlp.enabled` is `false`, the `patch-otel` init container writes the OTLP settings over the OTLP ConfigMap.
5. If the `otlp` values change the OTLP export, the `patch-egress` init container writes the OTLP hash over the egress gateway manifest.
6. If the `otlp` values change the OTLP export, the `patch-credential-provider` init container writes the OTLP hash over the manifest of the bundled credential provider.
7. The `deploy` container runs `ate-setup deploy` on the patched copy.

The Job and its ConfigMap carry a hash of the Job inputs in their names. A change to one of these inputs creates a new Job: the image, the patches, the config, the environment and the resources. The node selector, the tolerations, the service account, `backoffLimit` and `activeDeadlineSeconds` count too. The same inputs find the old Job, and nothing runs again. A repeat run on an installed cluster changes nothing.

### Patches

A patch is a kustomize `Component`. The chart applies the patches in the order of their names.

| Patch | Source | When |
|---|---|---|
| `10-atelet-no-credential-provider` | `charts/substrate-install/patches/` | Always. It removes the image credential provider flags and mounts of `atelet`. |
| `15-atelet-snapshot-detach-delay` | Generated from `atelet` | If `atelet.snapshotDetachDelay` is set. |
| `20-storage-profile` | Generated from `storage` | Always. |
| `25-atelet-selinux` | Generated from `selinux` | If `selinux.enabled` is `true`. |
| `27-otel-export` | Generated from `otlp` | If `otlp.endpoint` is set or `otlp.enabled` is `false`. |
| `28-otel-restart` | Generated from `otlp` | With `27-otel-export`. |
| `29-otel-restart-egress` | Generated from `otlp` | With `27-otel-export`. The `patch-egress` step applies it. |
| `31-otel-restart-provider` | Generated from `otlp` | With `27-otel-export`. The `patch-credential-provider` step applies it. |
| `30-postgres-sizing` | Generated from `postgres` | Always. |

To add a static patch, add a directory with a `kustomization.yaml` to `charts/substrate-install/patches/`. Start the name with a number. Each patch holds `test` operations, so the install stops if a new upstream release moves the field that the patch changes.

### Storage profiles

The patch `20-storage-profile` sets the object store settings on the `objectstore-plugin` sidecar of `ate-api-server` and of `atelet`. Both must agree, or the API server and `atelet` use different buckets. `ATE_STORAGE_BACKEND` is always `s3`, because the upstream default is GCS.

| Profile | Settings on both sidecars |
|---|---|
| `aws` | `ATE_STORAGE_BACKEND` and `AWS_REGION`. There are no static keys: the pods use the IAM role of the node. |
| `s3-compatible` | The same, plus `AWS_ENDPOINT_URL`, `AWS_S3_USE_PATH_STYLE`, `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` |

The snapshot location is `s3://<bucket>/`. You can set `config.storage.snapshotLocation` to `s3://<bucket>` or to a prefix in that bucket. A location in another bucket fails the render.

For `s3-compatible`, set `storage.s3Compatible.endpoint` and `pathStyle` (default `true`). Give the keys in one of two ways:

- Set `credentials.secretName` to an existing Secret in `ate-system`. The keys are named by `accessKeyKey` (default `access-key-id`) and `secretKeyKey` (default `secret-access-key`).
- Set `credentials.externalSecret.enabled` to `true`, with `storeName`, `storeKind` and the two remote keys. The chart renders an ExternalSecret in `ate-system` that creates the Secret `substrate-s3-credentials`. With `createNamespace: true`, Argo CD applies the namespace before the ExternalSecret (sync wave `-3`). The namespace carries `helm.sh/resource-policy: keep`, so a delete of the release does not remove it.

For `aws`, the pods read the node credentials through the instance metadata service. A pod is one network hop past the node, so the nodes must allow IMDSv2 with a hop limit of 2. This is not verified.

Do not add an expiry rule for objects to the bucket. A suspended actor keeps its state in a snapshot object, and that object can rest for months. You should add a rule that aborts incomplete multipart uploads after a few days. Objects that a failed checkpoint upload leaves behind are not removed.

### Postgres sizing

Upstream sets fixed resources on the bundled Postgres. A small node cannot schedule them next to the other control plane pods. The defaults of the `postgres` values are the upstream numbers:

| Value | Default |
|---|---|
| `postgres.resources.requests.cpu` | `"2"` |
| `postgres.resources.requests.memory` | `1Gi` |
| `postgres.resources.limits.cpu` | `"16"` |
| `postgres.resources.limits.memory` | `2Gi` |
| `postgres.storage` | `500Gi` |

Write the CPU and memory values as strings. The schema rejects other forms, zero and unknown keys. `examples/onprem/install-values.yaml` uses a CPU request of 250 millicores and a volume of 10 GiB.

The volume uses the default StorageClass. To use another class, set `config.ateapi.postgres.storageClass`. `charts/substrate-install/ci/aws-values.yaml` sets `gp3`. The chart passes this key to `ate-setup` unchanged, and no check verifies it on a cluster.

Limits:

- A StatefulSet cannot change its volume claim. Set `postgres.storage` before the first install. A later change fails the install.
- With `config.clusterSize: size10`, `ate-setup` sets the CPU and memory itself. Only `postgres.storage` applies.

### SELinux

On nodes that enforce SELinux, such as the RHEL family, the `atelet` and worker pods run as `container_t`. They cannot write `/var/lib/ate` and exit with `permission denied` (upstream issue #3597). Two switches fix it, and you must turn on both:

- `selinux.enabled` in `substrate-install` sets the type on the `atelet` pods (patch `25-atelet-selinux`).
- `selinux.enabled` in `substrate-workers` sets the type on the worker pods with a `MutatingAdmissionPolicy`.

| `selinux.type` | Node setup | `selinux.level` in `substrate-install` |
|---|---|---|
| `spc_t` (default) | None | Not needed |
| `container_engine_t` | `/var/lib/ate` labelled `container_file_t` at level `s0` | Required, for example `s0:c100,c200` |

With a type other than `spc_t`, a missing level fails the render. Without a fixed level, each container of the `atelet` pod gets its own MCS categories, and the object-store plugin cannot read the pod files.

Known limit of `container_engine_t`: the policy denies `atelet` the connection to the kubelet socket. The node then offers no `ate.dev/kvm` resource. The gVisor class does not need it. This limit was seen in the manual run, and no check verifies it. With a type other than `spc_t`, patch `25-atelet-selinux` removes the kubelet device plugin directory from `atelet`. `atelet` then logs one line and skips the device plugin. Without this, on a node with `/dev/kvm`, it logs a failed registration every 5 seconds. A confined type always turns off the device plugin, also with a policy that allows the kubelet socket. Upstream issue: agent-substrate/substrate#4351.

### Snapshot detach delay

When an actor is suspended, `atelet` keeps its latest snapshot on the node. A resume within the detach delay restores from these local files. After the delay, `atelet` deletes them, and a resume downloads the snapshot from object storage first. This cold restore can take several seconds. It can be longer than a caller waits, such as a webhook with a fixed timeout of 10 seconds.

`atelet.snapshotDetachDelay` sets the `--snapshot-detach-delay` flag of `atelet`. Empty keeps the upstream default of 30 minutes.

| Longer delay | Shorter delay |
|---|---|
| More resumes are fast, from the local files. | More resumes are cold restores. |
| Each suspended actor holds its snapshot on the node disk (`/var/lib/ate`) for longer. | The node disk is freed sooner. |
| The actor stays on its node for longer. | The actor can resume on any node sooner. |

The delay does not change how safe a snapshot is. `atelet` uploads it to object storage after `--snapshot-upload-delay` (5 minutes by default) in either case. If an actor resumes on a node that has no room for it, the control plane detaches that one actor early and restores it on another node. The node does not free its disk on its own, so a full node can make a resume fail.

Size the node disk for the snapshots of all the actors that are suspended within the delay. Use whole minutes or hours with up to 5 digits, such as `90m` or `24h`. The value must be 5 minutes or more, because `atelet` refuses a detach delay that is shorter than its upload delay. A lower value fails the render.

The patch changes the pod template of `atelet`, so a change of the value restarts the `atelet` pods.

### Trust a private CA on the egress gateway

The egress gateway ends the TLS of an actor and opens a new TLS connection to the real server. By default it verifies that server against the public roots in its image. A server behind a private CA then fails with a 503 and `upstream_failure TLS_error` in the gateway log. The gateway fails closed: a server with an untrusted issuer is never reached.

Upstream Substrate v1.1.0 reads the roots from a ConfigMap. The chart passes the setting on in the install document:

```yaml
config:
  atenet:
    egress:
      upstreamCABundleConfigMap: egress-roots   # NAME, or NAME/KEY. The default key is ca.crt.
```

The PEM bundle in that key **replaces** the roots of the gateway. If actors also reach public servers, the bundle must hold the public roots and your CA. The setting works on both profiles and on both data planes.

1. Build the bundle. With trust-manager, a `Bundle` makes it from the default CA package and your CA, and writes the ConfigMap in `ate-system`:

   ```yaml
   apiVersion: trust.cert-manager.io/v1alpha1
   kind: Bundle
   metadata:
     name: egress-roots
   spec:
     sources:
       - useDefaultCAs: true
       - inLine: |
           -----BEGIN CERTIFICATE-----
           ...
           -----END CERTIFICATE-----
     target:
       configMap:
         key: ca.crt
       namespaceSelector:
         matchLabels:
           kubernetes.io/metadata.name: ate-system
   ```

2. Create the ConfigMap before the install. On a new install, create the `ate-system` namespace first (`createNamespace: false`).
3. Set `config.atenet.egress.upstreamCABundleConfigMap` and run `helm upgrade`.

What the install does with it:

- Before it applies anything, `ate-setup` verifies that the ConfigMap exists and that the key holds only PEM X.509 certificates. A missing ConfigMap, a missing key or a malformed bundle fails the Job. The check is stricter than Envoy: it refuses a certificate that Go cannot parse.
- It mounts the key at `/run/egress-upstream-ca/ca-bundle.pem` in the gateway and points the upstream validation at that file.
- The chart renders no `Bundle` and no CA patch. If the `otlp` values change the OTLP export, the `patch-egress` step still puts the OTLP hash on the gateway pod.
- `egress.trustedCaPem` no longer exists. A render with any `egress` value fails with a message that names this setting.
- You can also set the bundle with the environment variable `ATE_EGRESS_UPSTREAM_CA_BUNDLE_CONFIGMAP` in `env`. Do not set both: a key in the install file wins over the variable, even an empty key, so the chart refuses both.
- The `egressTrustBundle` option of an actor is a separate setting. It mounts the trust bundle of the gateway in the actor pod, so a client in the actor trusts the CA of the gateway. This change does not touch it.

To rotate a CA:

1. Add the new CA to the ConfigMap, before the server switches its certificate.
2. Wait for the kubelet to sync the volume. The gateway loads the new file without a restart.
3. After the server uses the new certificate, remove the old CA from the ConfigMap.

A change to the ConfigMap does not change the install hash, so no new Job runs and the deploy check does not run again. A running gateway keeps its previous roots if the new file is malformed. At startup, a malformed file stops AgentGateway, and Envoy starts but fails every HTTPS origin (upstream docs). To pick up new public roots after a gateway image change, build the bundle again.

Anyone who holds a CA in the bundle can issue a certificate that the gateway accepts for any host name.

What is verified without a cluster: the render of both profiles, the schema, the refused inputs, that the OTLP hash stays, and that the manifest of the release keeps what the native patch of `ate-setup` replaces (`make test-image`). `make test-integration` installs with a test CA bundle in a ConfigMap. In its kind cluster it then verifies the mount, and that a rotated bundle and a malformed bundle reach the file in the running gateway pod without a restart. It records the time until the rotation arrives. Use `make test-integration-gateway` to check HTTPS requests against private origins before and after rotation. Its mixed bundle includes public roots, but the test contacts only in-cluster origins.

### OTLP export

Every control plane component reads the ConfigMap `ate-otel-config` with `envFrom`, and `ate-controller` copies it to the worker pods. Upstream v1.1.0 sets the collector address to a service that exists only on GKE. On other clusters, each component then logs `name resolver error: produced zero addresses` all the time.

| Values | Result |
|---|---|
| Default | The upstream address stays. |
| `otlp.endpoint` set | Traces and metrics go to that OTLP gRPC collector, for example `http://otel-collector.monitoring.svc:4317`. The address must start with `http://`: the `atelet` relay refuses `https`, and the schema refuses an address without a scheme. |
| `otlp.enabled: false` | No OTLP export. The control plane serves its metrics on `/metrics` only, for a Prometheus scrape. The worker pods export nothing. |

`otlp.enabled: false` removes the collector address and sets these keys:

- `OTEL_TRACES_EXPORTER` and `OTEL_LOGS_EXPORTER` to `none`.
- `OTEL_METRICS_EXPORTER` to `prometheus`.
- `ATE_WORKER_OTEL_TRACES_EXPORTER`, `ATE_WORKER_OTEL_LOGS_EXPORTER` and `ATE_WORKER_OTEL_METRICS_EXPORTER` to `none`.

Without the address, the OTLP relay of `atelet` and the Envoy tracing of `atenet-router` stay off too. The components still write their own logs to stdout. The records of actor events are not written anywhere, as with the upstream default.

`ate-setup` applies `ate-otel-config.yaml` on its own as well as in the base kustomization. The `patch-otel` step therefore builds that file with the patch `27-otel-export` and writes it back. The step fails if a new release changes the upstream address, so that the patch is reviewed again. `make test-image` runs this step on the real release file.

A pod reads `ate-otel-config` only when it starts. The patch `28-otel-restart` therefore puts a hash of the `otlp` values on the pod templates of `ate-api-server`, `ate-controller`, `atenet-router` and `atelet`. The patches `29-otel-restart-egress` and `31-otel-restart-provider` put the same hash on `atenet-egress` and on `k8s-credential-provider`. Since v1.1.0 the credential provider reads `ate-otel-config` too. `ate-setup` applies its manifest outside the base kustomization, and only if the k8s.io credential provider is selected. The `patch-credential-provider` step fails if that manifest no longer holds the Deployment or no longer reads `ate-otel-config`. The hash holds the `otlp` values only. A change of the policy ConfigMap `k8s-credential-provider-namespace-policy` rolls nothing: the provider rereads the mounted file. Do not set `config.otlpEndpoint`: `ate-setup` then restarts the control plane and the provider on its own. A change of the `otlp` values changes the hash, and those pods restart with a rolling update. `ate-setup` applies `atenet-egress` on its own, so the `patch-egress` step puts the same hash on it with the patch `29-otel-restart-egress`. `ate-controller` writes the settings into the worker Deployments. When it restarts, the worker pods roll too, and the actors on them move.

The agentgateway dataplane (`config.atenet.dataplane: agentgateway`) has its own collector address, which these values do not change. The default dataplane, `envoy`, reads the ConfigMap.

The endpoint must start with `http://`. The OTLP relay of `atelet` and the Envoy tracing do not support TLS to the collector.

Do not use `config.otlpEndpoint` for this. `ate-setup` applies it after each install and then restarts the whole control plane. The render fails if you set it together with the `otlp` values.

## Run workers

The `substrate-workers` chart renders one WorkerPool in the release namespace. The worker image is the gVisor `ateworker` image of the Substrate release, pinned by tag and digest. The tag must match the control plane release.

1. Copy `examples/onprem/workers-values.yaml` or `charts/substrate-workers/ci/aws-values.yaml`.
2. Set `pool.name`, `pool.labels` and `pool.nodeSelector`. The `workerSelector` of an actor must match `pool.labels`.
3. Set `workers.replicas`, `workers.cpu` and `workers.memory`.
4. Install the chart in the namespace of the pool.

| Value | Default | Meaning |
|---|---|---|
| `pool.name` | the release name | Name of the WorkerPool. The worker pods carry the label `ate.dev/worker-pool=<name>`. |
| `pool.labels` | `{}` | Labels of the WorkerPool. The `workerSelector` of an actor matches them. |
| `pool.nodeSelector`, `pool.tolerations` | `{}`, `[]` | Where the worker pods run |
| `image.tag`, `image.digest` | `v1.1.0` and its digest | The `ateworker-gvisor` image of the release |
| `workers.replicas` | `2` | Number of worker pods |
| `workers.cpu`, `workers.memory` | `"1"`, `2Gi` | Request and limit of each worker pod |
| `sandboxClass` | `gvisor` | The only value that the schema accepts |
| `selinux.enabled`, `selinux.type` | `false`, `spc_t` | See [SELinux on workers](#selinux-on-workers) |
| `observability.enabled` | `false` | See [Observability](#observability) |

The chart sets the limits equal to the requests, so each worker pod is Guaranteed. A worker must be larger than the actor it runs, because the API server counts a runtime overhead for each actor on top of its limits. A worker of exactly the actor's size can answer "no worker has room for the actor". You should run at least 2 workers: the golden snapshot holds one worker while an actor runs on another.

`atelet` tolerates the taint `ate.dev/sandboxClass:NoSchedule`. To reserve nodes for workers, taint them with `ate.dev/sandboxClass=gvisor:NoSchedule`.

### One CPU model for each pool

A gVisor snapshot depends on the CPU features of the worker that made it. A worker with other CPU features cannot restore it. Use one CPU model in each pool, and a second pool for other hardware.

- On AWS, use one instance type for the pool. One instance type can span processor generations, so prefer a family with one generation, such as `m6i`.
- On VMs, set a fixed named CPU model. Do not pass the host CPU through on mixed hardware.

### SELinux on workers

The `MutatingAdmissionPolicy` matches only pods with the label `ate.dev/worker-pool=<pool name>` in the release namespace. It has `failurePolicy: Fail`. Workers need no level. The policy needs `admissionregistration.k8s.io/v1`, and the chart renders no beta version. The chart assumes that Kubernetes 1.36 serves `v1`. This is not verified.

A new policy takes a few seconds to become active, and it does not change a pod that already exists. Argo CD applies the policy first (sync wave `-1`). With Helm, do these steps:

1. Install the chart with `--set workers.replicas=0`.
2. Wait a few seconds.
3. Upgrade the chart with the real `workers.replicas`.
4. If a worker pod started without the SELinux type, delete the pod.

### Observability

Set `observability.enabled` to `true` to render a Prometheus Operator `PodMonitor` for each entry in `observability.components`, a ConfigMap for each dashboard of the chart, and a ConfigMap for each dashboard in `observability.dashboards`. It is off by default, so a cluster without the Prometheus Operator can install the chart.

- Set `observability.podMonitorLabels` to the labels that your Prometheus selects.
- Each series carries the label `app` of its pod, for example `app="atenet-router"`.
- The PodMonitors select the control plane, not the pool. Turn observability on in one release only.
- The dashboard of the chart, **Agent Substrate**, shows the workers, the actor lifecycle, the snapshots, the router and the API. Two snapshot panels compare a resume from object storage (`latest`) with one from the node (`local`). The second panel shows each phase. Both draw a line at 10 seconds, a typical webhook timeout. The dashboard needs the `app` label that these PodMonitors add. The counts over a long time range are sampled more coarsely, so they can be a few percent low. At 30 days, one measured count was 4 percent low. After a gap in the data, a query compares a counter with its latest value of the 7 days before, or of 1 day for the latency histograms. A series that was away for longer counts its whole value again. That latest value is read in steps of 5 minutes, so after a gap a count can miss, or count twice, up to 5 minutes of events. A series that is away at the start of the range and restarts inside it can read high or low. To leave the dashboard out, set `observability.defaultDashboard` to `false`.
- The logs dashboard of the chart, **Agent Substrate logs**, reads Loki. It shows errors, a lifecycle timeline for each actor, the restore and checkpoint timing, and the logs of the control plane, the router and its tunnels, egress, the credential provider and the workers. Filter by control plane namespace, pool namespace, component, atespace, actor and text. The pool namespace lists each namespace with a container named `worker`, so narrow it if another app has one. A toggle hides the lines about telemetry that could not be exported. It needs a Loki data source. Each stream needs the labels `namespace`, `pod` and `container`, as the Kubernetes log source of Grafana Alloy sets them. To leave it out, set `observability.logsDashboard` to `false`.
- Upstream v1.1.0 ships no dashboard. The dashboard ConfigMaps carry the label `grafana_dashboard: "1"`. Change the label name with `observability.dashboardLabel`.

## Define actors

1. Copy `examples/onprem/actors-values.yaml` or `charts/substrate-actor/ci/aws-values.yaml`.
2. Add one entry to `actors` for each actor.
3. Install the chart.

The chart renders one ConfigMap for each actor, with the ActorTemplate and the egress policy. It creates no actor. The `substrate-registration` chart does that.

| Field | Required | Meaning |
|---|---|---|
| `name`, `atespace` | yes | DNS labels |
| `image` | yes | The image, pinned by digest. A tag alone fails the schema. |
| `resources.cpuMillicores`, `resources.memoryBytes` | yes | The limits of the actor |
| `command`, `args`, `env` | no | The process of the actor |
| `workerSelector` | no | Labels of the worker pool |
| `wakeupProbe` | no | `path`, `port` and `timeoutSeconds` (default 30) |
| `egress` | no | Rules with `protocol` (`http`, `https` or `tlsPassthrough`), `hostnames`, `ports` and an optional credential: `credential` for one header, or `credentials` for a list of up to 16 (see below) |
| `egressTrustBundle` | no | Mounts the egress gateway CA (see below) |
| `durableDirs` | no | Directories that stay when the actor moves to a new template: volume name to mount path (see below) |
| `actorNameFile` | no | If `true`, the actor finds its own name in the file `/run/ate/actor/name`, with no newline at the end. The actors of one template differ only by their name. Default `false`. |
| `warm` | no | If `true`, the registration Job resumes the actor when it is suspended. Default `false`. See below. |
| `templateOnly` | no | If `true`, the entry defines a template and no actor. Default `false`. See below. |
| `goldenSnapshot` | no | If `false`, the server builds no golden snapshot, and each new actor starts from the image. Only with `templateOnly: true`. Default `true`. See below. |
| `client` | no | A ConfigMap for the client that creates the actors. Only with `templateOnly: true`. See below. |

`snapshotStorageLocation` is the snapshot location of every template. The default is `objectstore://substrate-snapshots`. The examples and the integration test use `s3://<bucket>/<prefix>`, and only that form is verified. `actors` defaults to an empty list.

An entry with `templateOnly: true` is for a client that creates its own actors from the template, for example one actor for each user session. The registration Job registers the template and waits for its golden snapshot. It creates no actor and no egress policy, and the entry cannot be `warm`. The template name is the same as for an actor with the same fields. The client reads the name from the `template-name` key of the ConfigMap `<name>-actor`. The key changes before the golden snapshot exists. So before the client creates an actor, it must verify that the template status has `goldenSnapshotStatus.goldenTag`. With `goldenSnapshot: false` this tag never comes. The client verifies only that the template exists, and it tries again while the server answers NotFound.

To delete the actors of the client with the release, set `unregister.enabled` and `unregister.exclusiveAtespaces` in the registration chart.

The client must also create the egress policy of each actor. With `client`, the chart hands it over in a ConfigMap with the name `client.configMap`. It has the keys `template` (the name of the template), `image` and `egress-policy.yaml`, and each key of `client.data`. A template-only entry can have `egress` rules only with `client`, because nobody would get the rules without it:

```yaml
- name: task
  atespace: tasks
  templateOnly: true
  goldenSnapshot: false
  actorNameFile: true
  # image, resources and egress as for an actor
  client:
    configMap: task-client
    data: {model: example-model}
```

A golden snapshot is the memory of one process that every new actor of the template continues. Set `goldenSnapshot: false` when the actors must not share it, for example when the process does work at its start that depends on the name of the actor. Then the Job does not wait, and it does not prove that the image starts.

An egress rule replaces a header only when the actor sends that header. Set `credential` for one header, or `credentials` for several. A rule must not set both. Each entry has `header`, `prefix` (optional) and one source of the value: `credentialUri` for a stored secret, or `actorJwt` for a token that identifies the actor (see below). A header name must not repeat in a list, and the chart compares names without regard to case. Use a list when one host needs a different credential form for each client, for example `Authorization: Basic` for one tool and a custom token header for another:

```yaml
egress:
  - protocol: https
    hostnames: [api.example.com]
    credentials:
      - header: Authorization
        prefix: "Basic "
        credentialUri: ate-secret://secrets/reviews/basic-auth
      - header: X-Api-Token
        credentialUri: ate-secret://secrets/reviews/api-token
```

Two rules for the same host and port are refused by the control plane, so the list must be in one rule.

With `actorJwt`, the server at the other end can verify which actor sent a request:

```yaml
credential:
  header: Authorization
  prefix: "Bearer "
  actorJwt:
    audiences: [https://proxy.example.com]
    expirationSeconds: 900
```

`audiences` holds 1 to 16 names of the servers that accept the token. A name has up to 512 characters, and the chart takes only printable ASCII. `expirationSeconds` is from 300 to 3600. Agent Substrate signs the token, and its subject is `actor/<atespace>/<name>`. The server must verify the signature, the issuer, the audience, the start time (`nbf`), the expiry and the full subject. The same keys sign tokens with a `worker-for-actor/` subject, and the server must refuse those. See [Actor JWTs](https://github.com/agent-substrate/substrate/blob/v1.1.0/docs/guides/actor-jwts.md) for the claims and the keys.

- The gateway replaces a header and never adds one. A request without the header reaches the server without a token, so the server must refuse it. The actor must send the header with any value.
- Do not give a new actor the name of a deleted one. The subject stays the same, and for up to 40 minutes the gateway can send the token of the old actor (agent-substrate/substrate#2208).

An `https` egress rule ends TLS at the egress gateway, so the application must trust the gateway CA. Set `egressTrustBundle: true`. The chart then mounts the gateway CA and the public roots in one file, `/run/ate/egress-trust-bundle/trust-bundle.pem`. Point the application at the file, for example with `SSL_CERT_FILE`. Python `requests` reads `REQUESTS_CA_BUNDLE`.

A change of the image or of another template field moves the actor to a new template. Its root filesystem then restarts from the image, and only its durable directories stay. Put the data that must survive an update in `durableDirs`:

```yaml
durableDirs:
  home: /home/agent
  workspace: /workspace
```

- A durable directory starts empty. It hides the files that the image has at that path.
- It belongs to root and has the mode `0777`, so each user can write to it. `git` refuses a repository at the mount path itself, because another user owns it. Set `safe.directory` for that path.
- Choose the directories before the first registration. The server refuses to move an existing actor when a name, a path or the number of directories changes. The Job then holds the actor. To change them, you must delete the actor, and its state is lost.

## Register actors

An ActorTemplate, an Actor and an EgressPolicy are not Kubernetes resources. They live in the control plane database, and only `kubectl ate` writes them. The `substrate-registration` chart runs one Job that registers the actors of the `substrate-actor` chart.

The account of a registration release must not own the control plane. Only one account does: the operator. It is a second release of the same chart, with no actors, in `ate-system`. Its values set `operator: true`. Its Job creates each atespace and makes the account of one agent the only owner of it. That role covers the actors, the templates, the egress policies and the access policy of this atespace, and nothing else.

| Account | Role | Can do |
|---|---|---|
| `ate-system/substrate-operator` | Bootstrap owner | Everything. Anyone who can create a pod or a token in `ate-system` can act as it. |
| The account of a registration release | `owner` of its atespace | Everything in its atespace, and grant roles in it. |
| A client in `accessBindings` | `editor` or `viewer` of the atespace | See the table of roles in the upstream guide. |

To set it up:

1. Set `config.ateapi.authz.bootstrapOwners` of `substrate-install` to `system:serviceaccount:ate-system:substrate-operator`, which is also the default of the chart. Do not add `ate-client`: each user of `kubectl ate` can act as it.
2. Set `config.preview` to `PerTemplateSnapshotLocation`. Each template names its snapshot location, and the server accepts that only with this preview gate.
3. Copy `examples/onprem/operator-values.yaml`. Add one entry to `accessBindings` for each atespace, with the role `owner` and the account of its registration release.
4. Label the namespace of each registration release with `ate.dev/api-access=true` (see [Access of the Job](#access-of-the-job)).
5. Install the release in `ate-system`, as step 14 of the [quick start](#quick-start) does.

To add an agent, add its entry to the operator values and install the release of the agent. The order does not matter, because the Job of the agent waits for its role. To remove an agent:

1. Delete its release, and wait until it is gone. The `unregister` hook empties the atespace.
2. Remove its entry from the operator values, and sync the operator. It deletes the empty atespace.

In the other order, the operator can delete the empty atespace, and with it the role of the account, before the hook ends. Then each try of the hook fails with `PermissionDenied`. If this happens, add the entry again and sync the operator: the hook gets its role back and succeeds.

None of these steps changes `bootstrapOwners`, so the control plane does not restart.

The operator sets the owners exactly:

- An owner that the list does not name loses the role, and every other role that it has in that atespace.
- If the list names a new account and no old owner stays, the other bindings go too, because the old owner wrote them. The registration of the new account writes its own bindings again. So an agent can move to another namespace.
- The operator adds the other roles of its list, and does not remove editors and viewers.
- An atespace that is not in the list goes if it is empty. An atespace with objects stays, with its policy, because the `unregister` hook of a removed agent needs its role. The log prints its bindings.

The operator then verifies who can reach each atespace, because the owner of an atespace writes its policy. The Job fails, and names the accounts, in each of these cases:

- A member of a listed atespace is not in the namespace of an owner that the list names for it. If a client must run in another namespace, name it with its role in `accessBindings` of the operator.
- A member of an atespace that is not in the list is in the namespace of a listed owner. That instance would reach the actors of the old one.
- The global access policy has a member. It gives a role in every atespace.

Before you give a namespace to another instance, delete the old atespace:

1. Delete the release of the old agent, and wait until it is gone.
2. If the `unregister` hook did not run, delete the actors, the templates and the tags of the atespace with `kubectl ate delete`.
3. Remove the entry from the operator values, and sync the operator.
4. Verify as the operator that `kubectl ate get atespace <name>` answers NotFound.
5. Add the new instance.

Use a new atespace name for each new agent. Upstream checks the rights of a call before it writes, and knows an atespace only by its name. So a call of the old agent that is still running can land on a new atespace with the same name ([known limitations](https://github.com/agent-substrate/substrate/blob/v1.1.0/docs/guides/authorization.md#known-limitations)). If you must use the name again:

1. Verify that every pod of the old agent is gone.
2. Verify as the operator that `kubectl ate get atespace <name>` answers NotFound.
3. Wait 5 minutes, so that no call is still running.
4. Add the agent again.

To use `kubectl ate` as the operator, set `ATE_CLIENT_SERVICE_ACCOUNT=substrate-operator`. You need the right to create a token of that account.

#### Correct an access policy

An update replaces the whole policy, and the server accepts it only with the `uid` and the `version` of the live policy. So start from an export:

1. Export the policy: `kubectl ate get access-policy -a <atespace> -o yaml >policy.yaml`.
2. Remove the members that must go from `bindings` in the file. If a binding has no member left, remove the whole binding. Keep `metadata` as it is.
3. Apply the file: `kubectl ate update access-policy -a <atespace> -f policy.yaml`.
4. If the answer is `Aborted`, the policy changed after the export. Start again at step 1.
5. Sync the operator again.

For the global policy, use `--global` in place of `-a <atespace>`.

### Move an existing install to the operator

An older install lists the registration accounts in `bootstrapOwners`.

1. Label the namespace of each registration release with `ate.dev/api-access=true`.
2. In one commit, take this version of the charts for every release, set `bootstrapOwners` to the operator only, and add the operator release with one entry for each atespace that exists.
3. Sync, and verify that the Job of the operator succeeds.
4. If the Job fails and names accounts, remove each account that you do not want ([Correct an access policy](#correct-an-access-policy)). Name each client that must stay in `accessBindings` of the operator. Then sync again.
5. Verify the accounts in the namespace of each instance: `kubectl ate get access-policy -a <atespace> -o yaml`.

Steps 3 to 5 matter because an old account owned everything. It could have given a role to anyone, and such a grant outlives the move.

The order of the syncs does not matter. A bootstrap owner exists only in the configuration of `ate-api-server`, so the old accounts lose that right when the new pod replaces the old one. A registration Job that runs in between waits for its role. The actors, their state and the bindings of other clients stay. `make test-integration-roles` tests this move.

The service account name is `<release>-substrate-registration`, cut to 40 characters. If the release name already contains `substrate-registration`, the name is the release name. `serviceAccount.name` replaces it.

Then install the chart with the same values file as the actor release, and set `image.digest`.

| Value | Default | Meaning |
|---|---|---|
| `snapshotStorageLocation`, `actors` | as in `substrate-actor` | Must be the same as in the actor release |
| `substrate.namespace` | `ate-system` | The namespace of `ate-api-server` |
| `image.digest` | all zeros | Digest of the registration image. The all-zero digest never pulls. |
| `operator` | `false` | `true` makes this release the operator. It must be in `ate-system` and have no actors. |
| `accessBindings` | `[]` | Roles to grant. Each entry has `atespace`, `role` (`viewer`, `editor` or `owner`) and `members`. The Job must be an owner of the atespace. It adds the members to the access policy of the atespace. It removes nobody, except that the operator sets the owners exactly. So a revoke of another role is manual ([Correct an access policy](#correct-an-access-policy)). A member has the prefix `user:`. |
| `unregister.enabled` | `false` | Runs an Argo CD PreDelete hook Job when the Application is deleted. It deletes each actor, then its templates. A template-only entry has no actor of its own, so only its templates are deleted. After each actor delete, the hook lists the actors again and keeps each template that an actor still uses, such as an actor of another client, an actor with the name of the entry that is still listed, or an actor of another agent whose name shares the first 52 characters. A template-only entry has no actor, so an actor with its name is an actor of another client. If the list fails, the hook fails and deletes no template. NotFound counts as done. The hook keeps the atespace and its access policy, so a repeat still has its role and succeeds. The operator deletes the atespace when it is empty. Turn it on only with Argo CD: Helm does not know the hook, so `helm install` would run the Job at once and delete the actors. A delete that skips the finalizer does not run the hook. Then run `kubectl ate delete` by hand. |
| `unregister.exclusiveAtespaces` | `false` | Set it to `true` if no other release uses the atespaces of the actors. The hook then deletes every actor, template and tag in them, also those that a client created at run time. If a client creates an object during the removal, the hook fails and its next try deletes the object. |
| `waitSeconds` | `900` | The limit of each wait: for the role of the account in its atespace, for `ate-api-server` and for each golden snapshot. A wait that times out fails the Job. The wait for a deleting actor, and for the golden snapshot of the new template of an actor, uses the same limit, but it holds the actor and the Job goes on. |
| `actorDataWaitSeconds` | `300` | The limit of the wait for the ConfigMap of an actor. The ConfigMap never comes when the values of the actor do not render. The Job then fails and does not try again, so that Argo CD can sync a corrected commit. |
| `backoffLimit`, `activeDeadlineSeconds` | `2`, `1800` | Retries, and the time limit of the whole Job. The limit counts all tries together, and a retry does not reset it. The waits add up, so the Job can stop at the limit before a try ends. Set it above the total of the waits that you expect. |
| `ttlSecondsAfterFinished` | `86400` | Time before a finished Job is deleted |
| `job.annotations` | Argo CD `Sync` hook, `BeforeHookCreation`, sync wave `1` | Annotations of the Job. With Helm only, you can set it to `null`, as the integration test does. |
| `serviceAccount.name` | `""` | Replaces the generated service account name |

### What the Job does

1. It waits until each actor ConfigMap holds the expected template name and egress hash.
2. It waits until `ate-api-server` answers and its account has a role in the atespace. A bootstrap owner creates a missing atespace.
3. It creates the template and the actor if they are missing.
4. If an actor uses an older template, the state of the actor decides the next step (see the table below).
5. It updates the egress policy in place.
6. It deletes the older templates of the actor that no actor uses.
7. If an actor has `warm: true` and is suspended, it resumes the actor.
8. If an actor was busy or held, the Job fails and names the actor and the reason.

A sync never deletes an actor. Only `unregister` deletes actors: those of its own plan, or with `exclusiveAtespaces` every actor of its atespaces. A held or busy actor keeps its state, its template and its egress policy, and the Job leaves its templates alone. The Job reads an actor again after each refusal and each change of state, so it does not act on a read that an earlier step made old. Each step reads the live state first, so a retry is safe. The Job goes on with the other actors and the bindings when it holds an actor, and fails at the end with the reason for each. A wait for a deleting actor that times out holds the actor. After the first such timeout, later waits check once, so one stuck cluster adds one wait to the run. An Aborted answer means another operation holds the actor: the Job reads the actor again and tries again, up to 5 reads for each actor. A read of the egress policy that fails, other than NotFound, fails the Job.

The server never builds a failed golden snapshot again. So a later run of the Job deletes the failed template and creates it again, unless an actor uses it. A cause that is gone, such as a registry that did not answer, then needs no manual step.

A race remains between the last read and the revert. `kubectl ate revert actor` in Substrate v1.1.0 has no flag for a version or uid guard, although the API accepts one, and the server accepts a revert from the running state too. If another client resumes a crashed actor after the Job has read it and before the revert arrives, the revert discards that running execution. To avoid this, take one of these steps before you sync while an actor is crashed:

1. Stop or pause the clients that can resume the actor, such as a webhook sender or a wake-up job.
2. Or revert the actor yourself once, with a client that sets the version guard, and then sync.

The Job cannot set the guard until `kubectl ate` exposes it.

| State of the actor | What the Job does | If it cannot |
|---|---|---|
| Missing | Creates it. | Fails with the server error. |
| No state, `ACTOR_STATE_UNSPECIFIED` or a state that this release does not know | Holds the actor before it looks at the template, also when the template is current. It makes no egress update and no cleanup. | Run `kubectl ate get actor <name> -a <atespace> -o json`, then sync again. |
| Suspended, older template | Proves the new template first: it waits until the server has built the golden snapshot. Then it moves the actor in place. The actor keeps its identity and volumes, and its memory and root filesystem restart from the new template. | If the new template does not start, for example because its image cannot be pulled, the Job holds the actor. The actor keeps working on its old template. If the server refuses the move, the Job reads the actor again. If it runs now, it is busy. If it is still suspended, the Job holds it with its state and template. Read the server message in the log. Keep the old template in the values until the owner of the actor decides. |
| Crashed | Reverts it, keeping the latest durable snapshot if one exists, then reads it again. If its template is older, it then moves the actor as above. | If the server refuses the revert, the Job reads the actor again. If another client has reverted it, the Job goes on. If it is still crashed, the Job holds it. Read the server message in the log. |
| Reverting | Calls the revert again. The server finishes a request that an earlier run or client left in this state. Waiting alone never finishes it. Then the Job reads the actor again. | If the server refuses, the Job reads the actor again, and holds it if it is still reverting. |
| Deleting | Waits until the delete is done, then creates the actor. The Job sends no delete. | If the delete is not done after `waitSeconds`, the Job holds the actor. If an operator or an interrupted `unregister` started the delete, run the same delete again by hand, then sync. |
| Running, resuming or suspending, with an older template | Leaves it. This is a busy actor. | Suspend it, or wait until it suspends, and sync again. |

The Job deletes an older template only when no actor of the same atespace uses it. The check lists the actors of the atespace of the entry. It does not list other atespaces, because the Job holds roles in the atespaces of its own entries and the chart does not widen them for this check. An actor of another atespace that uses a template of this atespace is not seen. The server runs a golden actor for each template, in the atespace of the template, and names it after the uid of the template. The Job does not count that actor as a user, and counts every other actor, also when its name is close to a uid. If the list gives no uid, the Job counts every actor.

For a template-only entry, the Job does these steps instead of steps 3 to 7:

1. It creates the template if it is missing.
2. If `goldenSnapshot` is not `false`, it waits until the server has built the golden snapshot of the template. If the build failed, the Job fails and shows the error, and the next run creates the template again.
3. It deletes the older templates of the entry that no actor uses. An actor that another client created keeps its template, and the log names each template that stays.

A webhook sender gives up after about 10 seconds, and the first start of an actor can take longer. A warm actor has started before the first request, so the router answers inside its park window. The actor stays running until something suspends it. If another chart suspends idle actors (the chart `substrate-idle-suspend` in kube-ai-agents does), the Job resumes a warm actor on each sync, so the actor is running after a deploy and is suspended again after its idle time.

A template is immutable, so its name carries a hash of the actor fields that make the template and the snapshot location. `warm`, `templateOnly`, `client` and `egress` are not part of it. A change to the image, command, environment, resources, worker selector, probe, durable directories, `actorNameFile` or `goldenSnapshot` gives a new template. A change to the egress rules does not: the policy changes in place. `make test-contract` fails if the two charts compute different names.

If an actor was busy, suspend it and sync again. If an actor was held, read the reason in the log. The default values set Argo CD hook annotations, so Argo CD runs the Job on every sync. The Kubernetes TTL controller deletes a finished Job after `ttlSecondsAfterFinished` (default 86400 seconds).

### Access of the Job

The Job sends a projected token of its own service account, with the audience `api.ate-system.svc`. It calls the Service at `dns:///api.ate-system.svc:443`. Two things decide whether that works:

- **The network.** The NetworkPolicy of upstream admits only pods in a namespace with the label `ate.dev/api-access=true`. You make the namespace, so you set the label: `kubectl label namespace <namespace> ate.dev/api-access=true`. The chart changes no namespace. If the label is missing, the Job times out and its log names the label. The operator needs no label on `ate-system`, because its chart adds a NetworkPolicy for its Job only.
- **The role.** The server checks the token and the access policy on every call.

The account has no right in Kubernetes. `kubectl ate` lists ClusterTrustBundles to verify the server, and default Kubernetes RBAC allows that for every service account.

> **Warning:** never give an account of an agent `pods/portforward`, or `list` on pods, in `ate-system`. RBAC cannot name a pod that changes on every rollout, so the right covers every pod. A forward to a pod of `atenet-egress` reaches listeners that trust each caller, and they give out the credentials of every actor.

## Call an actor through the router

A client in the cluster reaches an actor through the ingress router `atenet-router`. The router resumes a suspended actor and routes the request. The charts include no client.

1. Add the client identity to `config.ingressAllowedSPIFFEIDs` in `substrate-install`: `spiffe://<trust domain>/ns/<namespace>/sa/<service account>`.
2. Give the client pod a pod certificate of the signer `podidentity.podcert.ate.dev/identity`.
3. Make the client trust the ClusterTrustBundle of the signer `servicedns.podcert.ate.dev/identity`.
4. Send the request to `https://atenet-router.ate-system.svc` on port 443.
5. Set the header `ate-target-actor` to `<atespace>/<actor>`.
6. Make the actor listen on port 80. The router reaches the actor on port 80.

`config.ingressAllowedSPIFFEIDs` is one comma-separated string. A set value replaces the list. This path is not verified by any check.

## Images

CI builds two multi-arch (`amd64` and `arm64`) images on every push to `main` and pushes them to GitHub Container Registry. The tag is `main-<short commit>`.

| Image | Holds | Used by |
|---|---|---|
| `ghcr.io/bbaliyan/kube-agent-substrate/substrate-install` | `ate-setup`, `kustomize` and the release checkout | `substrate-install` |
| `ghcr.io/bbaliyan/kube-agent-substrate/substrate-registration` | `kubectl-ate`, `jq`, `curl` and `bash` | `substrate-registration` |

The install image builds `ate-setup` from the release tag and verifies the pinned commit. The registration image holds the `kubectl-ate` binary of the upstream release and verifies its pinned SHA256. A running Job downloads nothing. The charts pull each image by digest. To read a digest, run `docker buildx imagetools inspect <image>:main-<short commit>`. The CI job summary also shows it.

## Upgrade

### Take a new Substrate release

When upstream publishes a release, Renovate opens one pull request named `substrate release`, with the label `upstream-release`. Renovate never merges it. The pull request changes these together:

- `SUBSTRATE_TAG` and `SUBSTRATE_COMMIT` in the install Dockerfile and the integration test counter Dockerfile.
- `SUBSTRATE_TAG`, the two `kubectl-ate` URLs and their SHA256 checksums in the registration Dockerfile. Renovate takes the checksums from the files of the release.
- `substrate.version` of `substrate-install`.
- `appVersion` of the two charts that have one.

Renovate does not change the worker image of `substrate-workers`. In the same pull request, set `image.tag` to the new release and `image.digest` to the digest of that tag. To read it, run `docker buildx imagetools inspect ghcr.io/agent-substrate/substrate/ateworker-gvisor:<tag>`. `make test-release-pins` fails while any pin names another release. `make verify-release-upstream` checks the pins against the upstream tag, the release files and the worker image in the registry.

1. Read the release notes of the new release.
2. Wait for the CI jobs `commit`, `image` and `integration`. The `image` job applies every patch to the manifests of the new release. A patch fails the build if upstream moved what it patches. The job also fails if the `kubectl-ate` binary is not the release and commit of the install image.
3. Merge the pull request.
4. After the `publish` job pushes the new images, read their digests (see [Images](#images)).
5. Follow the steps below to move a cluster to the new release.

### Move a cluster to a release

0. If an actor is running and its work matters, suspend it (see below).
1. Set `substrate.version` in `substrate-install` to the new release.
2. Set `image.tag` and `image.digest` in `substrate-workers` to the worker image of the new release.
3. Set `image.digest` of the install and registration images to an image built for that release.
4. Run `helm upgrade` for each chart, in the order of the quick start.

The inputs of the install Job change, so a new Job runs. The new release rolls the worker pods. Upstream gives actors 30 minutes after SIGTERM, and then an actor that is still running crashes.

To lose no work, run step 0 first. If an actor is running, suspend it with a synchronous snapshot: `kubectl ate suspend actor <name> -a <atespace> --mode=sync`. A suspended actor does not crash on the roll.

In a shared atespace, give each actor and template-only entry a unique prefix within the first 52 characters. Cleanup matches that prefix and can remove unused templates with the same prefix.

If an actor crashes, the registration Job reverts it. The actor keeps its identity, volumes and latest durable snapshot, if any. A successful revert does not guarantee a snapshot exists. Work since the last durable snapshot is lost. Do not change `postgres.storage` on an installed cluster.

### Move from `egress.trustedCaPem`

The native setting is made for a clean install. This chart does not move a running install in place, and nothing here promises that it can. An earlier chart version made the CA input `egress.trustedCaPem`. The current chart removes it and fails the render if it finds it.

If a cluster uses `egress.trustedCaPem`, keep it on the earlier chart version and the earlier release pins. Do not upgrade until you have provisioned the replacement:

1. Create a new ConfigMap in `ate-system` with the public roots and your CA, in the key `ca.crt`. Give it a name that is not `egress-ca-bundle`. Build it on its own, for example with a second trust-manager `Bundle` that has another name.
2. Verify that the key holds only PEM certificates, and that it holds the public roots as well as your CA.
3. Remove `egress.trustedCaPem` from the values and set `config.atenet.egress.upstreamCABundleConfigMap` to the new ConfigMap.
4. Run `helm upgrade`.

Warning: the earlier chart made a trust-manager `Bundle` and a ConfigMap, both named `egress-ca-bundle`, and a patch that mounted that ConfigMap in the gateway. If you delete the `Bundle` or the ConfigMap before the gateway has a new roots file, a new gateway pod cannot start, because its volume is missing. Helm can remove the `Bundle` when the upgrade no longer renders it. So the replacement must exist and be verified first. Delete the old `Bundle` and ConfigMap only after the gateway pod runs with the new bundle.

If the install Job fails:

1. Read the log of the Job. If the check of `ate-setup` named the ConfigMap, fix the ConfigMap. The check runs before `ate-setup` applies anything, so the running control plane is unchanged.
2. Run `helm upgrade` again with the same values.
3. If the Job failed after it applied the gateway, the gateway has only the public roots until a good run. Requests to servers behind your CA fail with a 503. Fix the cause and run `helm upgrade` again.
4. If you must restore the earlier state at once, run `helm rollback` to the earlier revision. This path is not verified here.

## Checks

| Command | Where | What it verifies |
|---|---|---|
| `make test-commit` | the kube-devenv image | YAML lint, chart lint and render with `kubeconform`, unit tests, the registration script against stubs, the template name contract, the `examples/onprem/` values and a secret scan |
| `make test-image` | a host with Docker, `helm` and `awk` | Builds the install image and applies the patches to the real release manifests: the credential provider patch, the storage profile of each `ci` values file, the atelet SELinux patch, the Postgres sizing, the `patch-egress` step and the `patch-credential-provider` step |
| `make test-image-registration` | a host with Docker | Builds the registration image, runs its tools and verifies the release and commit of `kubectl-ate` |
| `make test-integration` | a host with Docker, `kubectl`, `helm`, `jq`, `curl` and `openssl` | The full lifecycle on kind, including the snapshot steps |
| `make test-integration-policy-reload` | the same as `make test-integration` | Manual. Installs on kind with the credential provider, and verifies the reload of its policy file. It stops after that and skips the worker pool, the actor and the snapshot steps |
| `make test-integration-gateway` | the same as `make test-integration` | Manual. Sends requests from a probe actor through the installed gateway to check credential injection, denial, malformed policies, TLS trust and the token of an actor. See [the test procedure](docs/release-v1.1.0.md#the-data-plane-through-the-gateway) |
| `make test-integration-roles` | the same as `make test-integration` | Manual. Moves an install with the old list of bootstrap owners to the operator, then runs the role steps below |
| `make test-upstream-provider-reload` | a host with Docker and the network | Manual. Runs the reload tests of the credential provider from the source of the pinned release, in the pinned Go image. They check the grant, the refusal, a malformed file and a missing file. They call the authorizer in process |

CI runs `make test-commit`, `make test-image`, `make test-image-registration`, `make verify-release-upstream` and `make test-integration`. The four manual targets, `make test-integration-policy-reload`, `make test-integration-gateway`, `make test-integration-roles` and `make test-upstream-provider-reload`, are not in CI and not in `make test-commit`. The render checks do not prove that an install works.

`tests/otel-provider/test-image.sh` is the `patch-credential-provider` part of `make test-image`. It runs the step in the install image on the real `k8s-credential-provider.yaml`. It verifies that the hash lands on the Deployment, that it follows the `otlp` values only, that the policy mount stays, and that the step fails with its message if the manifest drops the Deployment or the `envFrom`.

`tests/egress-ca/test-image.sh` is the `patch-egress` part of `make test-image`. It renders the step with an OTLP setting and the native bundle, and runs it in the install image on the real `atenet-egress.yaml`. It verifies four things:

- The OTLP hash lands on the gateway once, and the marker `#ATE_EGRESS_INJECT_FLAGS` stays once, at the indent of the flags.
- The markers and placeholders that `ate-setup` replaces later are still there, and so are the upstream validation file `sds-egress-upstream-validation.yaml` and the `envoy` container that the native bundle patch of `ate-setup` replaces.
- The kinds of the manifest and the root file name do not change.
- The step fails, and leaves the manifest unchanged, if the marker is missing.

The test does not mount a bundle and does not run the patch of `ate-setup`. `make test-integration` covers the mount.

`make test-ready-pod` tests the filter that the integration test uses to pick one pod of the gateway or the credential provider. `make test-policy-status` tests the filter that reads the status page of the provider. `make test-integration-overlay` verifies that the opt-in values turn the provider on and the ordinary values keep it off. `make test-integration-isolation` runs `tests/integration/run.sh` with fake `docker` and `kind` programs, and verifies that it refuses a cluster or registry name that is in use and deletes only what it created. These four run in `make test-commit`. The first three need only `jq` and `helm`. The last needs only `bash`.

### Integration test

`make test-integration` builds the images, starts a local registry and a one-node kind cluster, and runs the charts. Set `KEEP_CLUSTER=1` to keep the cluster after the run. The files are in `tests/integration/`.

The run creates one kind cluster and one registry container, and deletes only those. If the cluster name or the registry name is in use, or if `docker ps` fails, the run stops at the start and changes nothing. The run owns the registry from the moment `docker create` gives its id, and removes it by that id. It owns the cluster only after `kind create` succeeds and exactly one node container carries the label of the cluster. If `kind create` fails, the run deletes and diagnoses nothing by the cluster name, because a late collision looks like a partial create. Kind removes what it created on a failure, but a node container may remain. Remove a leftover node only if you can confirm this run created it. At the end, the run deletes the cluster only if the label still names the node that it recorded. If the label shows another node, or docker fails, it skips the deletion and says so. The ordinary run uses the name `substrate-int`. The policy run uses `substrate-int-policy`, so the two do not collide. Set `KIND_CLUSTER_NAME` to use another name. A cluster that you kept with `KEEP_CLUSTER=1` blocks the next run with the same name until you delete it. The harness does download kind and pull public images during the builds, and it creates synthetic test credentials for the object store in its own cluster. The `make test-integration-isolation` mocks cover the refusal, the failed lookup, the failed create, a late collision, a replaced node and the cleanup. A small gap stays: `kind delete cluster` takes a name, so a cluster that replaces the node between the check and the call is still deleted. It needs `docker`, `kubectl`, `helm`, `jq`, `curl` and `openssl`, and it stops at the start if one is missing.

`make test-integration-policy-reload` is the manual mode. It uses the same harness and private kubeconfig, with its own cluster name, and adds the values of `tests/integration/credential-provider-values.yaml`, which turn the bundled credential provider on. The install and the native CA step run first. Then it selects one provider pod and reads its `/statusz` page through a port-forward on a random local port. It then:

1. Verifies that the policy starts empty.
2. Grants `policy-probe-ns` to the atespace `policy-probe` in the policy ConfigMap, and waits until the page shows the grant.
3. Writes a malformed policy, and waits until the page shows the error and still shows the grant.
4. Writes an empty policy, and waits until the grant is gone and the error is clear.
5. After each change, verifies that the pod has the same uid and restart count.

It logs the seconds until each change shows. The policy steps use synthetic names, create no Secret and send no request. They read only the status page of the provider, through the port-forward. They do not use an external endpoint. The harness around them does what the section above says. The mode stops after the policy steps, so the worker pool, the actor registration, the suspend and resume, and the snapshot steps do not run in it. Only `make test-integration` covers snapshot restore. It leaves the provider off.

What this mode does not verify: a refused or allowed credential request through the gateway. The provider accepts only the identity of the gateway, and the sample actor makes no request through it. The Go tests of the release cover the grant, the refusal, the malformed file and the missing file, and `make test-upstream-provider-reload` runs them. Those tests call the authorizer in process on a file that they swap. They send no gRPC call and use no mTLS, no gateway and no projected ConfigMap volume. The time that the run reports includes the polling of the status page, which makes the provider reread the file.

It verifies:

- The install with the `s3-compatible` profile and RustFS, and a repeat install that changes nothing. The test creates `ate-system` first and sets `createNamespace: false`. Only the unit tests cover `createNamespace: true`.
- The native CA bundle of the egress gateway, on one gateway pod that the test selects: the mount, the projected file after a rotation, and the file after a malformed update. The pod must stay the same. The test does not verify what Envoy trusts, so it asserts no rejection of a malformed bundle by Envoy. It writes the Envoy log to the log directory.
- A worker pool, and the SELinux admission policy on the worker pods. kind does not enforce SELinux, so the test verifies only the patch.
- The registration of one actor, and a repeat run that changes nothing.
- Resume, suspend and a restore from RustFS after the node-local snapshot is dropped. The snapshot uploads as a multipart object.
- A template change that moves a suspended actor and keeps its durable directory, and a Job that fails on a running actor.
- An egress change that updates the policy in place.
- The roles. The account of one agent cannot read or change an object of another agent, an access policy outside its atespace or the list of atespaces. No account of an agent has a right in `ate-system`, and a port-forward to the egress gateway is forbidden. An agent is added and removed with no manual step, and the removal deletes an actor that another client created.
- The pods request no more than 4 CPUs, the size of a GitHub runner.

It does not verify: IAM access to S3, SELinux enforcement, observability, credential injection, the private CA of the egress gateway, a client that calls the router, several actors, several nodes, a CPU model mismatch, TLS to the registry or the object store.

## Workaround ledger

Each workaround, the upstream issue behind it, and what to remove when the issue is fixed. Upstream is `agent-substrate/substrate`. An issue marked "not verified" has no reference in the code or tests of this repo.

| Workaround | Why | Upstream issue | Remove when fixed |
|---|---|---|---|
| The install Job, its image and its patches | Upstream installs with `ate-setup` and ships no Helm chart | #79 | The Job and the install image |
| Patch `10-atelet-no-credential-provider` | `atelet` expects a credential provider for images on the node | #2669, #3667 | The patch |
| Patch `20-storage-profile` | The default backend is GCS, and the settings repeat in each container | #3668, #2378 | The patch |
| Placeholders for `gcp.projectID` and `storage.transferGSAName`, and `context` | `ate-setup` treats a cluster that is not kind as GCS | #3651 (not verified) | The placeholders |
| Patch `25-atelet-selinux` and the worker admission policy | The pods run as `container_t` and cannot write `/var/lib/ate` | #3597 | Both `selinux` switches |
| Patches `27-otel-export`, `28-otel-restart`, `29-otel-restart-egress` and `31-otel-restart-provider`, the steps `patch-otel`, `patch-egress` and `patch-credential-provider`, the build files `otel-build`, `egress-build` and `provider-build`, and the checks `tests/egress-ca/test-image.sh` and `tests/otel-provider/test-image.sh` | The default OTLP address exists only on GKE, and `config.otlpEndpoint` cannot turn the export off | #1258 | The patches, the step and the `otlp` values |
| Patch `30-postgres-sizing` and the `patch-postgres` step | Upstream hardcodes the Postgres sizing | #3167, #3168 | The patch, the step and the `postgres` values |
| The stub `PodMonitoring` CRD | The manifests hold a `PodMonitoring` object, and `ate-setup` stops without the CRD | #2589 | The stub |
| PodMonitors in `substrate-workers` | Upstream ships only the GKE `PodMonitoring` kind | #2589 | The PodMonitors |
| gVisor class only | microVM assets need a cloud CLI outside kind | none known | `sandboxClasses: gvisor` in the chart |
| One CPU model for each pool | A gVisor snapshot depends on the CPU features | #1657 (not verified) | The rule |
| No expiry rule on the bucket | A failed checkpoint upload leaves objects behind | #610 (not verified) | The rule |
| The registration Job | Actors, templates and egress policies are not Kubernetes resources | none known | The registration chart |
| A hash in the template name, and a compare of the live egress policy | A template has no metadata and cannot change | none known | The hash |
| Move an actor only while it is suspended | The server refuses to move a running actor | none known | The busy-actor gate |
| The operator release, and the wait of the Job for its role | Only a global owner can create an atespace, and an atespace and its access policy have no declarative form | none known | The operator release |
| The Job passes its own token | `kubectl ate` falls back to the shared `ate-client` account | none known | The token |
| The NetworkPolicy of the operator release | The policy of upstream admits a namespace only as a whole | none known | The policy |
| `--preview` in the registration Job | Each template names a snapshot location, which is a preview feature | none known | The flag |
| The access bindings of the registration Job | Substrate v1.1.0 has no declarative access policy | none known | The `accessBindings` value |
| The `examples/onprem/` values and the cluster requirements page | Upstream ships no profile for self-managed clusters | #1782 (not verified) | The examples |
| RustFS with large multipart uploads, verified with one multipart snapshot only | Large sparse uploads can fail | #3921 (not verified) | The note, once a check covers 64 to 128 MiB and parallel uploads |

## License

Apache-2.0.
