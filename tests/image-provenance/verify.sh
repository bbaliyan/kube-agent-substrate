#!/usr/bin/env bash
# Usage: verify.sh METADATA_FILE IMAGE COMMIT SOURCE_URL
# Reads the digest of the publish build and inspects that digest in the registry.
# Prints IMAGE@DIGEST only if it holds linux/amd64 and linux/arm64. Both need the
# labels and a BuildKit provenance attestation that name the commit and the
# repository. Any other result is an error.
# A script, because docker buildx has no command that asserts labels or provenance.
set -euo pipefail

fail() { echo "image provenance: $*" >&2; exit 1; }

test $# = 4 || fail 'usage: verify.sh METADATA_FILE IMAGE COMMIT SOURCE_URL'
metadata=$1 image=$2 commit=$3 source_url=$4
is_digest='^sha256:[a-f0-9]{64}$'

[[ $commit =~ ^[a-f0-9]{40}$ ]] || fail "not a full commit: '$commit'"
[[ -n $image && -n $source_url ]] || fail 'the image and the source URL must be set'
digest=$(jq -er '."containerimage.digest"' "$metadata" 2>/dev/null) && [[ $digest =~ $is_digest ]] ||
  fail "no digest in '$metadata'"

index=$(docker buildx imagetools inspect "$image@$digest" --raw) || fail "cannot read the index of $image@$digest"
# Attestation manifests have the platform unknown/unknown.
platforms=$(jq -r '.manifests[] | select((
  .platform.os == "unknown" and .platform.architecture == "unknown" and
  .annotations["vnd.docker.reference.type"] == "attestation-manifest"
) | not) | "\(.platform.os)/\(.platform.architecture) \(.digest)"' <<<"$index" 2>/dev/null | sort) || platforms=
names=$(cut -d' ' -f1 <<<"$platforms" | paste -sd' ' -)
[[ $names == 'linux/amd64 linux/arm64' ]] || fail "$image: expected the platforms linux/amd64 linux/arm64, found '$names'"

provenance=$(docker buildx imagetools inspect "$image@$digest" --format '{{json .Provenance}}') || fail "cannot read the provenance of $image@$digest"

while read -r platform manifest; do
  arch=${platform#linux/}
  [[ $manifest =~ $is_digest ]] || fail "$arch: bad digest '$manifest'"
  jq -e --arg of "$manifest" 'any(.manifests[];
    .annotations["vnd.docker.reference.type"] == "attestation-manifest" and
    .annotations["vnd.docker.reference.digest"] == $of)' <<<"$index" >/dev/null ||
    fail "$arch: no attestation manifest for $manifest"
  config=$(docker buildx imagetools inspect "$image@$manifest" --format '{{json .Image}}') || fail "$arch: cannot read $image@$manifest"
  field() { jq -r "$1 // empty" <<<"$config"; }
  got=$(field '"\(.os)/\(.architecture)"')
  [[ $got == "$platform" ]] || fail "$arch: config is for '$got'"
  got=$(field '.config.Labels["org.opencontainers.image.revision"]')
  [[ $got == "$commit" ]] || fail "$arch: revision is '$got', expected $commit"
  got=$(field '.config.Labels["org.opencontainers.image.source"]')
  [[ ${got%.git} == "$source_url" ]] || fail "$arch: source is '$got', expected $source_url"

  # SLSA v1, then the SLSA v0.2 shape of older BuildKit.
  vcs() {
    jq -r --arg p "$platform" --arg key "$1" '.[$p].SLSA |
      (.runDetails.metadata.buildkit_metadata.vcs // .metadata["https://mobyproject.org/buildkit@v1#metadata"].vcs)
      | .[$key] // empty' <<<"$provenance" 2>/dev/null
  }
  got=$(vcs revision) || got=
  [[ $got == "$commit" ]] || fail "$arch: provenance revision is '$got', expected $commit"
  got=$(vcs source) || got=
  [[ ${got%.git} == "$source_url" ]] || fail "$arch: provenance source is '$got', expected $source_url"
done <<<"$platforms"

echo "$image@$digest"
