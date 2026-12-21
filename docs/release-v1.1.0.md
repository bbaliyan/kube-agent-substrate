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
- TLS is not tested. No test sends a request to an origin that a private CA signs, or to an untrusted issuer. The kind runs do not use TLS to the object store.
- Enforcement is not tested. The status page reports the grants that the provider loaded, not a refused or allowed request. No test sends a credential request through the gateway: the provider accepts only the identity of the gateway. `make test-upstream-provider-reload` calls the authorizer in process and sends no gRPC call. CI does not run it or `make test-integration-policy-reload`.
- The OTLP hash on `k8s-credential-provider` is verified on the real v1.1.0 manifest (`make test-image`). No cluster has shown that the provider pod rolls when the `otlp` values change, or that a policy-only change leaves it alone.
- The comment in `charts/substrate-install/templates/_helpers.tpl` that `atelet` exits when `ATE_STORAGE_BACKEND` is set was written for v1.0.1. These runs did not verify that it still holds.
- The refusal and failure paths of `tests/integration/run.sh` are verified only with mocked tools (`make test-integration-isolation`).

## The data plane through the gateway

No test in this repo sends a request through the egress gateway. The upstream tests below do, but they cannot run on the kind cluster of `tests/integration/run.sh` without more work than this repo should carry. All paths are in the pinned commit.

What upstream has:

- `internal/e2e/suites/egressmitm/upstreamcabundle_test.go:62` (`TestEgressUpstreamCABundle`) skips unless `E2E_EGRESS_UPSTREAM_CA_BUNDLE_CONFIGMAP` is set. It makes an origin with a private CA (`:128`). A cleartext fetch must give 200 (`:94`), and an HTTPS fetch must give 503 (`:98`). It then adds the CA to the bundle (`:103`) and waits for 200 with no gateway restart (`:114`, `:120`). It uses no public origin: `hack/setup-e2e-egress-ca-bundle-kind.sh:51` and `:59` only copy the public roots of the gateway image into the bundle.
- `internal/e2e/suites/egresscredinject/egresscredinject_test.go:142` (`TestActorEgressCredentialInjection`) verifies that the origin receives the injected credential (`:109-120`), that no header is added when the actor sends none, and that a namespace outside the policy gives 403 (`:300-303`). It has no revoke step. `internal/e2e/credprovider.go:66` applies the policy and restarts the provider (`:100`), so it does not test the reload.

Why they do not run here:

1. Both tests are Go tests of the upstream module `internal/e2e`. They build their origin and probe images with `ko` (`internal/e2e/manifest.go:114`). The kind nodes of this harness reach the registry only at its address on the kind network, so the `KO_DOCKER_REPO` that the host pushes to is not the address that the nodes pull from.
2. The CA test reinstalls the gateway with `go run ./cmd/ate-setup deploy atenet` (`hack/setup-e2e-egress-ca-bundle-kind.sh:80-83`). That replaces the gateway that this chart's Job installed, so it would not test this chart's pass-through.
3. `hack/setup-e2e-egress-tls-kind.sh:78` patches the gateway Deployment with its own init container and volume, so that it trusts the origins of the suites. The CA test runs it first (`.github/workflows/pr-workflow.yaml:394`). This chart does not render that patch, and a `helm upgrade` can undo it.
4. Both tests deploy a probe actor that fetches URLs (`internal/e2e/probe.go:86`), built with `ko`. The sample actor of this harness only counts.

Smallest runtime procedure that is not guesswork, on a disposable kind cluster that only you own:

1. Check out the pinned commit of the upstream repo, and follow `hack/setup-e2e-egress-ca-bundle-kind.sh` and the header of `TestEgressUpstreamCABundle` for the CA test. This shows that the pinned gateway does what the native setting says. It does not show that this chart passes the setting on.
2. Follow the header of `TestActorEgressCredentialInjection` (`go run ./cmd/ate-setup --kind deploy atenet --credential-provider='{"name":"k8s.io"}'`, then `hack/setup-e2e-egress-tls-kind.sh`, then `hack/run-e2e-kind.sh ./internal/e2e/suites/egresscredinject`) for the grant and the default deny.
3. For a revoke through the gateway, edit the policy ConfigMap after step 2 and fetch the echo origin again. No upstream test does this, so the procedure is new, and the result is evidence for this repo only.

To test this chart instead, the harness needs an actor image that fetches a URL and a node-reachable registry address for `ko`. Both are new work, and neither is started here.
