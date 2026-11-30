#!/usr/bin/env bash
# Runs the patch-egress step of the install Job, as the chart renders it, inside the install image
# against the real release manifest, with and without a private CA. A shell script because the check needs a few files and cases that a
# Makefile recipe cannot hold readably. Usage: IMAGE=substrate-install:local tests/egress-ca/test-image.sh
set -euo pipefail

image="${IMAGE:?set IMAGE to the install image}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
build="$root/build/egress-ca"
values="$root/charts/substrate-install/ci/aws-values.yaml"
render=(helm template r "$root/charts/substrate-install" -f "$values" --set-string "egress.trustedCaPem=-----BEGIN CERTIFICATE-----TEST")

rm -rf "$build"

# Each file below is what the chart puts in the config map or the Job, cut out by its key.
# cut_files <directory> <patches> <helm template command...>
cut_files() {
  local out="$1" patches="$2" name file
  shift 2
  mkdir -p "$out/patches" "$out/egress-build"
  "$@" -s templates/configmap.yaml > "$out/configmap.yaml"
  for name in $patches; do
    mkdir -p "$out/patches/$name"
    awk -v key="  patch-$name: " 'index($0,key)==1{f=1;next} f&&/^    /{sub(/^    /,"");print;next} f{exit}' "$out/configmap.yaml" > "$out/patches/$name/kustomization.yaml"
  done
  awk '/^  egress-build: /{f=1;next} f&&/^    /{sub(/^    /,"");print;next} f{exit}' "$out/configmap.yaml" > "$out/egress-build/kustomization.yaml"
  "$@" -s templates/job.yaml | awk '/name: patch-egress/{f=1} f&&/- \|$/{s=1;next} s&&/^              /{sub(/^              /,"");print;next} s{exit}' > "$out/step.sh"
  for file in $(printf 'patches/%s/kustomization.yaml ' $patches) egress-build/kustomization.yaml step.sh; do
    test -s "$out/$file" || { echo "the chart renders no $file for the egress patches"; exit 1; }
  done
}
cut_files "$build/ca" "26-egress-trusted-ca 27-egress-grpc" "${render[@]}"
cut_files "$build/default" "27-egress-grpc" helm template r "$root/charts/substrate-install" -f "$values" --set egress.grpcInfoLogs=true

docker run --rm --user 0 --entrypoint sh -v "$build:/in:ro" "$image" -euc '
  setup() {
    rm -rf /work && mkdir /work && cp -a /opt/substrate/. /work/ &&
    mkdir /work/manifests/ate-install/patches /work/manifests/ate-install/egress-build &&
    cp -r /in/$1/patches/. /work/manifests/ate-install/patches/ &&
    cp /in/$1/egress-build/kustomization.yaml /work/manifests/ate-install/egress-build/
  }
  # The names of the containers and of the ext-proc variables, in order. ate-setup patches the first
  # container by index, and a variable can only expand the variables before it.
  containers() { awk "/^kind: Deployment/{d=1} d&&/^      containers:/{c=1;next} c&&/^      [a-z]/{c=0} c&&/^      - |^        name: /" "$egress" | grep -o "name: .*" | paste -sd" " -; }
  extproc_env() { awk "/^kind: Deployment/{d=1} d&&/name: POD_NAME\$|name: POD_NAMESPACE\$|name: POD_UID\$|name: OTEL_RESOURCE_ATTRIBUTES\$|name: GRPC_/" "$egress" | sed "s/.*name: //" | paste -sd" " -; }
  upstream_env="POD_NAME POD_NAMESPACE POD_UID OTEL_RESOURCE_ATTRIBUTES"
  # The lines of the ext-proc container: from its list item to the volumes of the pod.
  extproc_block() { awk "/^kind: Deployment/{d=1} d&&/^      containers:/{c=1;next} c&&/^      - /{n++} c&&/^      [a-z]/{c=0} c&&n==2" "$egress"; }
  egress=/work/manifests/ate-install/atenet-egress.yaml

  # What ate-setup replaces later, as counts: the two kinds of ext_proc marker, the image placeholder and the Envoy config.
  later() { for p in "^ *#ATE_MITM_EXTPROC_FILTER" "^ *#ATE_MITM_EXTPROC_CLUSTER" "\${ENVOY_DATAPLANE_IMAGE}" "  envoy.yaml: |"; do grep -c -- "$p" "$egress" || true; done | paste -sd" " -; }

  setup default
  count() { grep -c -- "$1" "$egress" || true; }
  kinds_before=$(count "^kind:")
  test "$(later)" = "2 1 1 1"
  sh -ec "$(cat /in/default/step.sh)"
  test "$(count "^kind:")" -eq "$kinds_before"
  test "$(later)" = "2 1 1 1"
  test "$(grep -c "^ *#ATE_EGRESS_INJECT_FLAGS" "$egress")" -eq 1
  test "$(containers)" = "name: envoy name: ext-proc"
  test "$(extproc_env)" = "$upstream_env GRPC_ENABLE_TXT_SERVICE_CONFIG GRPC_GO_LOG_SEVERITY_LEVEL"
  test "$(extproc_block | grep -c "name: GRPC_")" -eq 2
  test "$(count "egress-ca-bundle")" -eq 0
  echo "patch-egress without a CA: the gRPC variables are at the end of the ext-proc variables, and the containers keep their order"

  setup default
  sed -i "s/name: atenet-egress$/name: atenet-egress-renamed/" "$egress"
  cp "$egress" /tmp/before.yaml
  if sh -ec "$(cat /in/default/step.sh)" >/dev/null 2>&1; then echo "the step passed although the Deployment is gone"; exit 1; fi
  cmp -s "$egress" /tmp/before.yaml || { echo "the failed step changed the manifest"; exit 1; }
  echo "patch-egress: fails when the egress Deployment is gone, and leaves the manifest alone"

  setup ca
  kinds_before=$(count "^kind:")
  flag_indent=$(grep -- "--envoy-admin-address" "$egress" | head -1 | sed "s/-.*//" | tr -d "\n" | wc -c)
  sh -ec "$(cat /in/ca/step.sh)"
  test "$(grep -c "^ *#ATE_EGRESS_INJECT_FLAGS" "$egress")" -eq 1
  marker_indent=$(grep "^ *#ATE_EGRESS_INJECT_FLAGS" "$egress" | sed "s/#.*//" | tr -d "\n" | wc -c)
  test "$marker_indent" -eq "$flag_indent"
  test "$(grep -c "mountPath: /etc/ssl/certs/ca-certificates.crt" "$egress")" -eq 1
  test "$(grep -c "name: egress-ca-bundle" "$egress")" -eq 3
  test "$(grep -c "egress-ca-sha256:" "$egress")" -eq 1
  test "$(count "name: GRPC_ENABLE_TXT_SERVICE_CONFIG")" -eq 1
  test "$(extproc_env)" = "$upstream_env GRPC_ENABLE_TXT_SERVICE_CONFIG"
  test "$(containers)" = "name: envoy name: ext-proc"
  test "$(count "^kind:")" -eq "$kinds_before"
  test "$(later)" = "2 1 1 1"
  echo "patch-egress: the credential marker stays once at the indent of the flags, the bundle is mounted, and every marker and placeholder that ate-setup replaces later is still there"

  setup ca
  sed -i "s|/etc/ssl/certs/ca-certificates.crt|/etc/ssl/certs/other.crt|" "$egress"
  cp "$egress" /tmp/before.yaml
  if err=$(sh -ec "$(cat /in/ca/step.sh)" 2>&1); then echo "the step passed although the manifest no longer reads the CA file"; exit 1; fi
  case "$err" in *"no longer reads"*) ;; *) echo "the step failed for another reason: $err"; exit 1;; esac
  cmp -s "$egress" /tmp/before.yaml || { echo "the failed step changed the manifest"; exit 1; }
  echo "patch-egress: fails with its message when the manifest stops reading the CA file, and leaves the manifest alone"

  setup ca
  sed -i "/#ATE_EGRESS_INJECT_FLAGS/d" "$egress"
  cp "$egress" /tmp/before.yaml
  if sh -ec "$(cat /in/ca/step.sh)" >/dev/null 2>&1; then echo "the step passed although the marker is missing"; exit 1; fi
  cmp -s "$egress" /tmp/before.yaml || { echo "the failed step changed the manifest"; exit 1; }
  echo "patch-egress: fails when the credential flag marker is missing, and leaves the manifest alone"
'
