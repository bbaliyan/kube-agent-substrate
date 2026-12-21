# Substrate v1.1.0: pins and provenance

This page records where each pin of the release comes from and how to verify it. It also lists the evidence that this change does not yet give.

## Pins

| Pin | Value | Where it is set |
|---|---|---|
| Release tag | `v1.1.0` | `images/substrate-install/Dockerfile`, `images/substrate-registration/Dockerfile`, `tests/integration/counter/Dockerfile`, `substrate.version` and `appVersion` of `substrate-install`, `appVersion` of `substrate-registration`, `image.tag` of `substrate-workers` |
| Commit of the tag | `16a64bfcacc70d0c151d3a4be810fe87632f34a5` | The install Dockerfile and the counter Dockerfile |
| `kubectl-ate-linux-amd64` | `sha256:249ad8d16424c61bc03a941f47212de70288a212407b95084d058532bced320e` | The registration Dockerfile |
| `kubectl-ate-linux-arm64` | `sha256:82f06112165fc7256b7721fbced6b10bce70caa815ff6e85c4d34e52cc0aeca0` | The registration Dockerfile |
| Worker image `ateworker-gvisor:v1.1.0` | `sha256:f2743fde2cf0a479ea4e0e058c62e4a3ca6ac09b3054384c1b3ce34aced9f6ca` (the multi-arch index) | `image.digest` of `substrate-workers` |

The tag `v1.1.0` is an annotated tag. Its object is `98439b14ecc47f0dbf8937dd3e67965fd1e6040b` and it points at the commit above. The release was published on 2026-12-15.

## Where each pin comes from

- The install image clones the tag and stops if `HEAD` is not the pinned commit.
- The registration image downloads each `kubectl-ate` file with `ADD --checksum`, so a different file fails the build. The checksums are the `digest` field that GitHub shows for the release assets.
- `make test-image-registration` runs `kubectl-ate --version` in the built image. The output must name the release and the commit of the install image.
- The worker image has no build step here. The digest is the index digest of the upstream tag.

## Verify the pins

1. Run `make test-release-pins`. It needs no network. It fails if one file names another release than the install image, or if the worker image has no digest.
2. Run `make verify-release-upstream`. It needs the network, `gh` and `docker buildx`. It fails if the tag points at another commit, if a `kubectl-ate` checksum differs from the release, or if the worker image tag has another digest. CI runs it in the `image` job.
3. Run `make test-install-hash`. It renders the install chart and shows that equal inputs keep the name of the Job and that a changed release, image digest, storage target, OTLP setting, CA or environment changes it.

The digest of the worker image is not an input of the install hash, because the workers chart owns it.

## Changed beyond the version bump

- Removed: the public input `egress.trustedCaPem`, the install patch `26-egress-trusted-ca` and the trust-manager `Bundle` template. The chart fails the render if `egress` is set.
- Replaced by: the native upstream setting `config.atenet.egress.upstreamCABundleConfigMap` of Substrate v1.1.0. The chart passes it on and refuses the environment variable `ATE_EGRESS_UPSTREAM_CA_BUNDLE_CONFIGMAP` next to it. The README describes the move for an existing install.
- Added: patch `31-otel-restart-provider` and the step `patch-credential-provider`, because the credential provider reads `ate-otel-config` since v1.1.0.
- The other patches of the install chart stay. All of them apply to the v1.1.0 manifests (`make test-image`).

## Evidence from kind

Both runs used commit `57db73f`, in an isolated CI environment: a kind cluster on amd64 with Kubernetes v1.37.0. The install and registration images were built in the run.

`make test-integration` passed in 517 seconds:

- The install used static keys and path-style access to RustFS.
- After a revert of the actor, the count of snapshot downloads of 128 MiB or more went from 0 to 1. The actor counters went from `3 3` to `4 4`.
- A repeat run changed nothing. A template swap on the suspended actor kept its uid, and its counters started again.
- A manual check found that the image ID of both worker pods matched the pinned index digest. The pods had zero restarts.
- The rotated CA bundle reached the gateway pod after 58 seconds.

`make test-integration-policy-reload` passed in 684 seconds:

- The status page of the provider showed the grant after 76 seconds.
- It showed the error of the malformed file after 79 seconds, and still showed the grant.
- It showed no grant and no error after 88 seconds.
- The provider pod kept its uid and had zero restarts.
- The rotated CA bundle reached the gateway pod after 61 seconds.

In the CA steps, Envoy logged a failed reload of the malformed bundle, and the gateway pod did not change.

A read of the status page makes the provider reread the file. So the policy times include the kubelet projection and the polling.

## Evidence still missing

- The install and registration images of this release are not published. Their digests do not exist yet.
- The AWS and S3-compatible examples are not rendered against published images. A real install on AWS, with IAM access to S3, is not run.
- arm64 is not run at runtime. CI only builds the arm64 images.
- The gateway test (below) is not run yet, so there is no evidence for TLS trust or enforcement. The kind runs do not use TLS to the object store.
- `make test-upstream-provider-reload` calls the authorizer in process and sends no gRPC call. CI does not run it, `make test-integration-policy-reload` or `make test-integration-gateway`.
- The OTLP hash on `k8s-credential-provider` is verified on the real v1.1.0 manifest (`make test-image`). No cluster has shown that the provider pod rolls when the `otlp` values change, or that a policy-only change leaves it alone.
- The comment in `charts/substrate-install/templates/_helpers.tpl` that `atelet` exits when `ATE_STORAGE_BACKEND` is set was written for v1.0.1. These runs did not verify that it still holds.
- The refusal and failure paths of `tests/integration/run.sh` are verified only with mocked tools (`make test-integration-isolation`).

## The data plane through the gateway

`make test-integration-gateway` sends requests of an actor through the egress gateway that the chart installed. It is manual, and CI does not run it. No run of it is recorded here yet.

The test uses the fixtures of the pinned release, built by `tests/integration/gateway/Dockerfile`:

- The probe actor fetches the URL that a request names.
- Three synthetic HTTPS origins run in the cluster. Each has a certificate of its own test CA.

The roots of the gateway come from `config.atenet.egress.upstreamCABundleConfigMap`. The test patches nothing on the gateway.

It verifies:

- A request without the credential header gets 200, and no header is added.
- Before the grant the credential request gets 403. After the grant the origin receives the injected credential.
- After the revoke the request gets 403.
- A malformed policy file keeps the last good policy, both after a grant and after a revoke. A valid file recovers it.
- The provider pod keeps its uid and does not restart in these steps.
- An origin of an untrusted CA gets 503, and the gateway log gives `CERTIFICATE_VERIFY_FAILED`.
- A rotation of the bundle from one CA to another moves the trust from one origin to the other.
- A bundle of the public roots and two private CAs trusts both origins, and still refuses the third.
- No log of the gateway, the provider, the router or `atelet` holds the credential.

Run it on a host with Docker, `kubectl`, `helm`, `jq`, `curl` and `openssl`:

1. Run `make test-integration-gateway`.
2. To keep the cluster after a failure, run `KEEP_CLUSTER=1 make test-integration-gateway`.

The test does not cover:

- A real publicly signed origin. The mixed bundle holds the public roots, but no request leaves the cluster.
- Credential injection over cleartext HTTP, token exchange and actor JWTs. The upstream suite `egresscredinject` covers them.
- A change of the value of the Secret.
- The AgentGateway data plane, and arm64 unless the host is arm64.

The upstream suites `egressmitm` and `egresscredinject` are not run. They build their images with `ko` and change the gateway with `ate-setup` or `kubectl patch`, so they do not test what this chart installs.
