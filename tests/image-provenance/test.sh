#!/usr/bin/env bash
# Offline tests of verify.sh. A fake docker answers from files. Needs bash and jq.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir "$work/bin"
cat > "$work/bin/docker" <<'FAKE'
#!/usr/bin/env bash
# docker buildx imagetools inspect REF (--raw | --format FORMAT)
file="$REGISTRY/${4#*@sha256:}"
case "$5" in --raw) file+=.raw ;; *) file+=.image ;; esac
cat "$file"
FAKE
chmod +x "$work/bin/docker"
export PATH="$work/bin:$PATH" REGISTRY="$work/registry"

image=ghcr.io/example/name
commit=1111111111111111111111111111111111111111
source_url=https://github.com/example/repo
hex() { printf "%064d" "$1"; }

config() { # file number, architecture, revision, source
  jq -n --arg a "$2" --arg r "$3" --arg s "$4" \
    '{os:"linux", architecture:$a, config:{Labels:{"org.opencontainers.image.revision":$r, "org.opencontainers.image.source":$s}}}' \
    > "$REGISTRY/$(hex "$1").image"
}

# A published image that must pass: two platforms and their attestations.
good() {
  rm -rf "$REGISTRY"; mkdir "$REGISTRY"
  jq -n --arg d "sha256:$(hex 0)" '{"containerimage.digest":$d}' > "$work/metadata.json"
  jq -n --arg a "sha256:$(hex 1)" --arg b "sha256:$(hex 2)" --arg c "sha256:$(hex 3)" '{manifests:[
    {digest:$a, platform:{os:"linux", architecture:"amd64"}},
    {digest:$b, platform:{os:"linux", architecture:"arm64"}},
    {digest:$c, platform:{os:"unknown", architecture:"unknown"}, annotations:{"vnd.docker.reference.type":"attestation-manifest"}}]}' \
    > "$REGISTRY/$(hex 0).raw"
  config 1 amd64 "$commit" "$source_url"
  config 2 arm64 "$commit" "$source_url"
}

edit_index() {
  jq "$1" "$REGISTRY/$(hex 0).raw" > "$work/edited"
  mv "$work/edited" "$REGISTRY/$(hex 0).raw"
}

verify() { bash "$here/verify.sh" "$work/metadata.json" "$image" "$commit" "$source_url"; }

passed=0
accepts() { # name
  out="$(verify)" || { echo "FAIL $1: refused"; exit 1; }
  test "$out" = "$image@sha256:$(hex 0)" || { echo "FAIL $1: prints '$out'"; exit 1; }
  passed=$((passed + 1))
}
refuses() { # name, expected error
  if out="$(verify 2>"$work/err")"; then echo "FAIL $1: accepted"; exit 1; fi
  test -z "$out" || { echo "FAIL $1: prints a reference"; exit 1; }
  grep -q -- "$2" "$work/err" || { echo "FAIL $1: wrong error"; cat "$work/err"; exit 1; }
  passed=$((passed + 1))
}

good; accepts 'current commit'
good; config 1 amd64 "$commit" "$source_url.git"; accepts 'source with .git suffix'

good; config 1 amd64 2222222222222222222222222222222222222222 "$source_url"; refuses 'stale amd64 commit' 'amd64: revision'
good; config 2 arm64 2222222222222222222222222222222222222222 "$source_url"; refuses 'wrong arm64 commit' 'arm64: revision'
good; config 1 amd64 "$commit-dirty" "$source_url"; refuses 'dirty checkout' 'amd64: revision'
good; config 1 amd64 '' "$source_url"; refuses 'no revision label' 'amd64: revision'
good; config 2 arm64 "$commit" https://github.com/other/repo; refuses 'other repository' 'arm64: source'
good; config 2 amd64 "$commit" "$source_url"; refuses 'config of another platform' 'arm64: config is'
good; edit_index 'del(.manifests[1])'; refuses 'missing platform' 'expected the platforms'
good; edit_index '.manifests += [.manifests[0]]'; refuses 'duplicate platform' 'expected the platforms'
good; edit_index '.manifests += [{digest:.manifests[0].digest, platform:{os:"linux", architecture:"s390x"}}]'; refuses 'extra platform' 'expected the platforms'
good; edit_index 'del(.manifests[2].annotations)'; refuses 'unknown platform without attestation' 'expected the platforms'
good; edit_index '.manifests[2].platform.architecture="amd64"'; refuses 'unknown OS with real architecture' 'expected the platforms'
good; edit_index '{config:{}, layers:[]}'; refuses 'single manifest' 'expected the platforms'
good; rm "$REGISTRY/$(hex 0).raw"; refuses 'image not in the registry' 'cannot read the index'
good; rm "$REGISTRY/$(hex 2).image"; refuses 'platform config not readable' 'arm64: cannot read'
good; echo '{}' > "$work/metadata.json"; refuses 'metadata without digest' 'no digest'
good; rm "$work/metadata.json"; refuses 'no metadata file' 'no digest'
good; commit=abc; refuses 'short commit' 'full commit'

echo "image provenance: $passed cases pass"
