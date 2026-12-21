#!/usr/bin/env bash
# Runs the patch-credential-provider step of the install Job, as the chart renders it, inside the install image
# against the real credential provider manifest of the release. A script because the check needs files and cases
# that a Makefile recipe cannot hold readably. Usage: IMAGE=substrate-install:local tests/otel-provider/test-image.sh
set -euo pipefail

image="${IMAGE:?set IMAGE to the install image}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
build="$root/build/otel-provider"
values="$root/charts/substrate-install/ci/aws-values.yaml"

prepare() {
  local case_dir="$build/$1"; shift
  mkdir -p "$case_dir/patches/31-otel-restart-provider" "$case_dir/provider-build"
  helm template r "$root/charts/substrate-install" -f "$values" "$@" -s templates/configmap.yaml > "$case_dir/configmap.yaml"
  helm template r "$root/charts/substrate-install" -f "$values" "$@" -s templates/job.yaml > "$case_dir/job.yaml"
  awk '/^  patch-31-otel-restart-provider: /{f=1;next} f&&/^    /{sub(/^    /,"");print;next} f{exit}' "$case_dir/configmap.yaml" > "$case_dir/patches/31-otel-restart-provider/kustomization.yaml"
  awk '/^  provider-build: /{f=1;next} f&&/^    /{sub(/^    /,"");print;next} f{exit}' "$case_dir/configmap.yaml" > "$case_dir/provider-build/kustomization.yaml"
  awk '/name: patch-credential-provider/{f=1} f&&/- \|$/{s=1;next} s&&/^              /{sub(/^              /,"");print;next} s{exit}' "$case_dir/job.yaml" > "$case_dir/step.sh"
  for file in patches/31-otel-restart-provider/kustomization.yaml provider-build/kustomization.yaml step.sh; do
    test -s "$case_dir/$file" || { echo "the chart renders no $file for the credential provider"; exit 1; }
  done
}

# Prints the OTLP hash that the step wrote, or fails with the message of the step.
# MUTATE is a sed expression that changes the real manifest before the step runs.
run_step() {
  docker run --rm --user 0 --entrypoint sh -e MUTATE="${2:-}" -v "$build/$1:/in:ro" "$image" -euc '
    rm -rf /work && mkdir -p /work/manifests/ate-install/patches /work/manifests/ate-install/provider-build &&
    cp -a /opt/substrate/manifests/egress-credential-injection /work/manifests/ &&
    cp -r /in/patches/. /work/manifests/ate-install/patches/ &&
    cp /in/provider-build/kustomization.yaml /work/manifests/ate-install/provider-build/ &&
    file=/work/manifests/egress-credential-injection/k8s-credential-provider.yaml &&
    kinds_before=$(grep -c "^kind: " "$file") &&
    if [ -n "$MUTATE" ]; then sed -i "$MUTATE" "$file"; fi &&
    sh -ec "$(cat /in/step.sh)" >&2 &&
    test "$(grep -c "^kind: " "$file")" = "$kinds_before" &&
    test "$(grep -c "ko://go.ate.dev/substrate/cmd/credential-provider/kubernetes-secrets" "$file")" = 1 &&
    test "$(grep -c "name: ate-otel-config" "$file")" = 1 &&
    ! grep -q "subPath" "$file" &&
    grep -c "k8s-credential-provider-namespace-policy" "$file" >/dev/null &&
    sed -n "s/^ *substrate-install\/otel-sha256: //p" "$file"
  '
}

prepare off --set otlp.enabled=false
prepare endpoint --set otlp.endpoint=http://otel-collector.monitoring.svc:4317
prepare off-again --set otlp.enabled=false --set storage.bucket=another-bucket

hash_off="$(run_step off)"
hash_endpoint="$(run_step endpoint)"
hash_again="$(run_step off-again)"
test "${#hash_off}" = 64 || { echo "no OTLP hash on the credential provider: [$hash_off]"; exit 1; }
test "$hash_off" != "$hash_endpoint" || { echo "another OTLP setting gives the same hash"; exit 1; }
test "$hash_off" = "$hash_again" || { echo "a change that is not an OTLP value changes the hash"; exit 1; }
echo "otel-provider: the hash is on the Deployment of the real manifest, follows the OTLP values only and leaves the policy mount alone"

refuses() {
  local out
  if out="$(run_step off "$1" 2>&1)"; then echo "the step accepts: $2"; exit 1; fi
  grep -q "$3" <<<"$out" || { echo "the step fails for another reason than: $2"; echo "$out" | tail -5; exit 1; }
}
refuses 's/name: ate-otel-config/name: other-config/' 'a manifest that no longer reads ate-otel-config' 'no longer reads ate-otel-config'
refuses 's/^  name: k8s-credential-provider$/  name: renamed-provider/' 'a manifest without the Deployment' 'no matches\|not found\|no resource'
echo "otel-provider: the step fails, with its message, when the manifest drops the envFrom or the Deployment"
