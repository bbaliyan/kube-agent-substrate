# Provenance of the published images

CI publishes `substrate-install` and `substrate-registration` from `main`. It then verifies both images in the registry.

## What CI verifies

- The digest that the publish build reports is in the registry.
- The digest holds `linux/amd64` and `linux/arm64`, and no other platform.
- Both platforms have the label `org.opencontainers.image.revision` with the full commit of the run.
- Both platforms have the label `org.opencontainers.image.source` with the URL of this repository.
- Each platform has its own attestation manifest.
- The SLSA provenance of each platform records the same commit and repository as the VCS revision and source.

The check reads SLSA v1 provenance and the older SLSA v0.2 shape of BuildKit.

CI uses the Buildx default provenance, `mode=min`. It records no build arguments.

The job summary shows the references `name@sha256:...` only if both images pass. If one image fails, the job fails and the summary names no image.

## What it does not show

- The labels and the attestations come from the build itself. They are not signatures.
- BuildKit does not verify the VCS revision and source. The build client sends them.
- The check does not verify the content of the attestation beyond these two values.
- Nothing is verified until a run on `main` passes. Before that run, no published digest is proven.
- The offline tests use a fake `docker`. They do not exercise a registry or Buildx.

## How to get the references

1. Open the CI run of the commit on `main`.
2. Open the summary of the run.
3. Copy the two references that include `@sha256:`.

If the summary has no references, do not use the `main-` tags of that commit.

## How to verify a change to the check

1. Run `make -C tests/image-provenance test`. It needs `bash` and `jq`.
