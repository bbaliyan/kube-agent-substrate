#!/usr/bin/env bash
# Runs the patch-egress step of the install Job, as the chart renders it, inside the install image
# against the real release manifest. The step puts the OTLP hash on the egress gateway and must leave
# what ate-setup patches later untouched, among them the markers and the upstream validation that the
# native CA bundle replaces. A shell script because the check needs a few files and cases that a
# Makefile recipe cannot hold readably. Usage: IMAGE=substrate-install:local tests/egress-ca/test-image.sh
set -euo pipefail

image="${IMAGE:?set IMAGE to the install image}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
build="$root/build/egress-ca"
values="$root/charts/substrate-install/ci/aws-values.yaml"
# The native bundle is set, as in a cluster that trusts a private CA. The step must not depend on it.
render=(helm template r "$root/charts/substrate-install" -f "$values" --set otlp.enabled=false --set config.atenet.egress.upstreamCABundleConfigMap=egress-roots)

rm -rf "$build"
mkdir -p "$build/patches/29-otel-restart-egress" "$build/egress-build"
cp -r "$root/charts/substrate-install/patches/." "$build/patches/"

# Each file below is what the chart puts in the config map or the Job, cut out by its key.
"${render[@]}" -s templates/configmap.yaml > "$build/configmap.yaml"
awk '/^  patch-29-otel-restart-egress: /{f=1;next} f&&/^    /{sub(/^    /,"");print;next} f{exit}' "$build/configmap.yaml" > "$build/patches/29-otel-restart-egress/kustomization.yaml"
awk '/^  egress-build: /{f=1;next} f&&/^    /{sub(/^    /,"");print;next} f{exit}' "$build/configmap.yaml" > "$build/egress-build/kustomization.yaml"
"${render[@]}" -s templates/job.yaml | awk '/name: patch-egress/{f=1} f&&/- \|$/{s=1;next} s&&/^              /{sub(/^              /,"");print;next} s{exit}' > "$build/step.sh"
for file in patches/29-otel-restart-egress/kustomization.yaml egress-build/kustomization.yaml step.sh; do
  test -s "$build/$file" || { echo "the chart renders no $file for the egress gateway"; exit 1; }
done
if grep -q 'ca-certificates.crt' "$build/step.sh" "$build/egress-build/kustomization.yaml"; then
  echo "the egress step still handles an inline CA"; exit 1
fi

docker run --rm --user 0 --entrypoint sh -v "$build:/in:ro" "$image" -euc '
  setup() {
    rm -rf /work && mkdir /work && cp -a /opt/substrate/. /work/ &&
    mkdir /work/manifests/ate-install/patches /work/manifests/ate-install/egress-build &&
    cp -r /in/patches/. /work/manifests/ate-install/patches/ &&
    cp /in/egress-build/kustomization.yaml /work/manifests/ate-install/egress-build/
  }
  egress=/work/manifests/ate-install/atenet-egress.yaml

  setup
  count() { grep -c -- "$1" "$egress" || true; }
  kinds_before=$(count "^kind:")
  filter_before=$(count "^ *#ATE_MITM_EXTPROC_FILTER")
  cluster_before=$(count "^ *#ATE_MITM_EXTPROC_CLUSTER")
  image_before=$(grep -cF "\${ENVOY_DATAPLANE_IMAGE}" "$egress" || true)
  envoy_before=$(grep -cF "  envoy.yaml: |" "$egress" || true)
  sds_before=$(grep -cF "  sds-egress-upstream-validation.yaml: |" "$egress" || true)
  roots_before=$(count "filename: /etc/ssl/certs/ca-certificates.crt")
  test "$filter_before" -eq 2 && test "$cluster_before" -eq 1 && test "$image_before" -eq 1 && test "$envoy_before" -eq 1 && test "$sds_before" -eq 1
  flag_indent=$(grep -- "--envoy-admin-address" "$egress" | head -1 | sed "s/-.*//" | tr -d "\n" | wc -c)
  sh -ec "$(cat /in/step.sh)"
  test "$(grep -c "^ *#ATE_EGRESS_INJECT_FLAGS" "$egress")" -eq 1
  marker_indent=$(grep "^ *#ATE_EGRESS_INJECT_FLAGS" "$egress" | sed "s/#.*//" | tr -d "\n" | wc -c)
  test "$marker_indent" -eq "$flag_indent"
  test "$(grep -c "substrate-install/otel-sha256:" "$egress")" -eq 1
  test "$(count "^kind:")" -eq "$kinds_before"
  test "$(count "^ *#ATE_MITM_EXTPROC_FILTER")" -eq "$filter_before"
  test "$(count "^ *#ATE_MITM_EXTPROC_CLUSTER")" -eq "$cluster_before"
  test "$(grep -cF "\${ENVOY_DATAPLANE_IMAGE}" "$egress" || true)" -eq "$image_before"
  test "$(grep -cF "  envoy.yaml: |" "$egress" || true)" -eq "$envoy_before"
  # What the native CA bundle of ate-setup replaces: the upstream validation file of the ConfigMap, and the envoy container.
  test "$(grep -cF "  sds-egress-upstream-validation.yaml: |" "$egress" || true)" -eq "$sds_before"
  test "$(count "filename: /etc/ssl/certs/ca-certificates.crt")" -eq "$roots_before"
  grep -q "^        name: envoy$" "$egress"
  echo "patch-egress: the credential marker stays once at the indent of the flags, the OTLP hash is on the gateway once, and every marker, placeholder and upstream validation file that ate-setup uses later is still there"

  setup
  sed -i "/#ATE_EGRESS_INJECT_FLAGS/d" "$egress"
  cp "$egress" /tmp/before.yaml
  if sh -ec "$(cat /in/step.sh)" >/dev/null 2>&1; then echo "the step passed although the marker is missing"; exit 1; fi
  cmp -s "$egress" /tmp/before.yaml || { echo "the failed step changed the manifest"; exit 1; }
  echo "patch-egress: fails when the credential flag marker is missing, and leaves the manifest alone"
'
