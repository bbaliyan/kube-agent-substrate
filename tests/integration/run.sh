#!/usr/bin/env bash
# The kind integration test. It installs Agent Substrate with the charts of this
# repo and the production images, registers a sample actor, and checks that the
# actor starts, suspends and resumes. See the README for what it covers.
#
# Why a script: the steps depend on each other and on the cluster (build, push,
# install, wait, read the live state, compare). No declarative tool sequences
# them. What can be declared is declared: the manifests and values in this
# directory hold every setting, and the script only applies them in order.
#
# Needs docker, kubectl, helm, jq, curl and openssl. POLICY_RELOAD=1 (make test-integration-policy-reload)
# installs the credential provider, verifies the reload of its policy and stops before the snapshot steps.
# GATEWAY=1 (make test-integration-gateway) installs the provider and runs gateway.sh in place of the snapshot steps:
# requests of an actor through the egress gateway.
# ROLES=1 (make test-integration-roles) runs roles.sh in place of the snapshot steps, from the old list of owners.
# Set KEEP_CLUSTER=1 to keep the cluster and the registry. Set KIND to use a kind binary that you already have.
#
# Isolation: the run creates a kind cluster and a registry container, and deletes only those. It never deletes a
# cluster or a container that exists before it starts. If the cluster name or the registry name is in use, or if
# docker cannot list the containers, it stops at once and touches nothing. The default names differ between the
# ordinary run and the policy run, so one does not collide with the other. Set KIND_CLUSTER_NAME to use another name.
#
# Ownership: the registry is ours from the moment docker create gives its id, and it is removed by that id. The
# cluster is ours only after kind create succeeds and exactly one node container carries the label of the cluster.
# That container id is recorded. If kind create fails, the run does not delete or diagnose anything by the cluster
# name, because a late collision cannot be told from a partial create. Kind removes what it created on a failure, and
# manual cleanup requires proof that this run created the node. At the end the run deletes the cluster only if
# the label still names the recorded container and no other. Any doubt skips the deletion and says so.
# tests/integration/isolation-test.sh verifies all of this with mocked tools.
set -euo pipefail

cd "$(dirname "$0")/../.."
root="$PWD"
here="$root/tests/integration"

pinned() { sed -n "s/^$1: *//p" "$here/versions.yaml"; }

if [ "${GATEWAY:-0}" = 1 ]; then default_cluster=substrate-int-gateway
elif [ "${POLICY_RELOAD:-0}" = 1 ]; then default_cluster=substrate-int-policy
elif [ "${ROLES:-0}" = 1 ]; then default_cluster=substrate-int-roles
else default_cluster=substrate-int; fi
cluster="${KIND_CLUSTER_NAME:-$default_cluster}"
registry_name="$cluster-registry"
# What this run created. The cleanup deletes these and nothing else.
cluster_created=0
node_id=
registry_id=
tmp="$(mktemp -d)"
logs="${LOG_DIR:-$tmp/logs}"
mkdir -p "$logs"
# Its own kubeconfig, so no kubectl call here can reach another cluster.
export KUBECONFIG="$tmp/kubeconfig"
export ATE_NAMESPACE=ate-system
network="${KIND_EXPERIMENTAL_DOCKER_NETWORK:-kind}"
kind_bin="${KIND:-$tmp/kind}"
release_ns=substrate-system
substrate_tag="$(sed -n 's/^ARG SUBSTRATE_TAG=//p' images/substrate-install/Dockerfile | head -1)"
started=$SECONDS
timings=()

step() {
  local now=$((SECONDS - started))
  printf '\n== [%4ss] %s\n' "$now" "$*"
  timings+=("$now $*")
}
log() { printf '%s\n' "$*"; }
fail() {
  log "FAIL: $*"
  exit 1
}

cleanup() {
  local code=$?
  [ -z "$proxy_pid" ] || kill "$proxy_pid" 2>/dev/null || true
  [ -z "$forward_pid" ] || kill "$forward_pid" 2>/dev/null || true
  # The diagnosis reads the cluster of this run, so it has nothing to read before the cluster exists.
  if [ "$code" -ne 0 ] && [ "$cluster_created" = 1 ]; then
    diagnose || true
  fi
  if [ "${KEEP_CLUSTER:-0}" != 1 ]; then
    delete_cluster_if_ours
    [ -z "$registry_id" ] || docker rm -f "$registry_id" >/dev/null 2>&1 || true
    rm -rf "$tmp"
  else
    kept="$tmp (kubeconfig, logs)"
    [ -z "$registry_id" ] || kept="the registry $registry_name, $kept"
    [ "$cluster_created" != 1 ] || kept="the cluster $cluster, $kept"
    log "Kept what this run created: $kept."
  fi
}
proxy_pid=
forward_pid=
trap cleanup EXIT

# The ids of the node containers that carry the label of the cluster. A failed docker call fails the function.
cluster_node_ids() { docker ps -a -q --filter "label=io.x-k8s.kind.cluster=$cluster"; }

# kind deletes by name, so check before the call that the name still means the node of this run.
delete_cluster_if_ours() {
  local current
  [ "$cluster_created" = 1 ] || return 0
  if current="$(cluster_node_ids)" && [ "$current" = "$node_id" ]; then
    "$kind_bin" delete cluster --name "$cluster" >/dev/null 2>&1 || log "kind could not delete the cluster $cluster. Verify that it is gone."
  else
    log "Did not delete the cluster $cluster. The node containers with its label are not the one that this run created ($node_id), or docker could not list them. Leave the cluster intact unless you can confirm this run created every node."
  fi
}

# Writes the state of the cluster to the log directory and prints the end of the
# logs that most often explain a failure.
diagnose() {
  log "== Diagnosis"
  {
    kubectl get pods -A -o wide
    kubectl get events -A --sort-by=.lastTimestamp | tail -60
    kubectl -n "$release_ns" get jobs,pods
  } >"$logs/diagnosis.txt" 2>&1 || true
  for job in $(kubectl -n "$release_ns" get jobs -o name 2>/dev/null); do
    kubectl -n "$release_ns" logs "$job" --all-containers --tail=-1 >"$logs/$(basename "$job").log" 2>&1 || true
  done
  for key in agent-a agent-b agent-c; do
    kubectl -n "$key" logs -l app.kubernetes.io/part-of=substrate-registration --tail=-1 >"$logs/$key.log" 2>/dev/null || rm -f "$logs/$key.log"
  done
  # A log of the gateway test can hold its credential, so that mode saves and prints no log of these pods.
  if [ "${GATEWAY:-0}" != 1 ]; then
    for pod in $(kubectl -n ate-system get pods -o name 2>/dev/null); do
      kubectl -n ate-system logs "$pod" --all-containers --tail=200 >"$logs/$(basename "$pod").log" 2>&1 || true
    done
  fi
  log "Pods that are not ready:"
  kubectl get pods -A --no-headers 2>/dev/null | awk '$4!="Running" && $4!="Completed"' | head -20 || true
  for f in "$logs"/*.log; do
    [ -f "$f" ] || continue
    log "-- last lines of $(basename "$f")"
    tail -n 12 "$f"
  done
  log "Full logs: $logs (kept only with KEEP_CLUSTER=1 or LOG_DIR)"
}

# Runs a command until it succeeds or the time is up.
wait_for() {
  local seconds="$1" what="$2" deadline
  shift 2
  deadline=$((SECONDS + seconds))
  until "$@" >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$deadline" ] || fail "timed out after ${seconds}s: $what"
    sleep 3
  done
}

# kubectl-ate with the token of the registration service account, like the Job.
ate() {
  kubectl-ate --preview --token-file "$tmp/token" "$@"
}
refresh_token() {
  kubectl -n "$release_ns" create token substrate-registration --audience "api.ate-system.svc" --duration 2h >"$tmp/token"
}
# The demo counter answers each request with three counters: memory, file and root filesystem.
# The file counter is in a durable directory. All three continue across a suspend and a resume only if the
# snapshot kept the state. After a move to a new template, only the file counter continues.
# The proxy uses the ate-client identity that kubectl ate creates from the kubeconfig.
proxy_port=$((20000 + RANDOM % 20000))
start_proxy() {
  kubectl-ate --preview proxy actor "${1:-counter}" "$proxy_port:80" -a "${2:-harness}" >"$logs/proxy.log" 2>&1 &
  proxy_pid=$!
  wait_for 60 "the proxy answers" curl -sf -m 20 "http://127.0.0.1:$proxy_port${3:-/readyz}"
}
counters() {
  local raw
  raw="$(curl -sS -m 60 "http://127.0.0.1:$proxy_port/")" || return 1
  echo "$raw" >>"$logs/counter-raw.txt"
  echo "$raw" | sed -n 's/^preserved memory count: \([0-9]*\) | preserved file counter: \([0-9]*\) | preserved rootfs counter: \([0-9]*\).*/\1 \2 \3/p'
}
# Verifies that the next request continues the counters from the values in $1.
expect_continued() {
  local before="$1" after want
  after="$(counters)"
  set -- $before
  want="$(($1 + 1)) $(($2 + 1)) $(($3 + 1))"
  [ "$after" = "$want" ] || fail "the actor lost state: counters were '$before', expected '$want' after the resume, got '$after'"
  log "counters continued: $before -> $after"
}
actor_state() { ate get actor counter -a harness -o json | jq -r '.status.state // ""'; }
actor_is() { [ "$(actor_state)" = "$1" ]; }

for tool in docker kubectl helm jq curl openssl; do
  command -v "$tool" >/dev/null || fail "$tool is not installed"
done

# Refuse to start when a name is in use. Nothing is deleted here: an existing cluster or registry is not ours.
[[ "$cluster" =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ ]] || fail "KIND_CLUSTER_NAME '$cluster' is not a valid cluster name"
# A failed docker call is not an empty answer: the run cannot tell that the names are free, so it stops.
found="$(cluster_node_ids)" || fail "docker could not list the containers, so the run cannot tell that the cluster name $cluster is free"
[ -z "$found" ] ||
  fail "a kind cluster named $cluster already exists. This run does not delete it. Set KIND_CLUSTER_NAME to another name."
found="$(docker ps -a -q --filter "name=^/$registry_name\$")" || fail "docker could not list the containers, so the run cannot tell that the name $registry_name is free"
[ -z "$found" ] ||
  fail "a container named $registry_name already exists. This run does not delete it. Set KIND_CLUSTER_NAME to another name."

# --- Cluster -----------------------------------------------------------------

step "Fetch kind $(pinned kindVersion)"
if [ -z "${KIND:-}" ]; then
  case "$(uname -m)" in
    x86_64) arch=amd64 sum="$(pinned kindSha256Amd64)" ;;
    aarch64 | arm64) arch=arm64 sum="$(pinned kindSha256Arm64)" ;;
    *) fail "unsupported architecture $(uname -m)" ;;
  esac
  curl -sSfL -o "$kind_bin" "https://github.com/kubernetes-sigs/kind/releases/download/$(pinned kindVersion)/kind-linux-$arch"
  echo "$sum  $kind_bin" | sha256sum -c - >/dev/null
  chmod +x "$kind_bin"
fi

step "Prepare the image builds"
# The Dockerfiles use $BUILDPLATFORM, which the legacy builder lacks. A Docker CLI that is
# only the binary (a CI container that mounts just that) has no buildx plugin, so fetch one.
if ! docker buildx version >/dev/null 2>&1; then
  case "$(uname -m)" in
    x86_64) arch=amd64 sum="$(pinned buildxSha256Amd64)" ;;
    aarch64 | arm64) arch=arm64 sum="$(pinned buildxSha256Arm64)" ;;
    *) fail "unsupported architecture $(uname -m)" ;;
  esac
  export DOCKER_CONFIG="$tmp/docker-config"
  mkdir -p "$DOCKER_CONFIG/cli-plugins"
  curl -sSfL -o "$DOCKER_CONFIG/cli-plugins/docker-buildx" "https://github.com/docker/buildx/releases/download/$(pinned buildxVersion)/buildx-$(pinned buildxVersion).linux-$arch"
  echo "$sum  $DOCKER_CONFIG/cli-plugins/docker-buildx" | sha256sum -c - >/dev/null
  chmod +x "$DOCKER_CONFIG/cli-plugins/docker-buildx"
fi

step "Build the images in the background"
# The three builds share nothing, so they run together. The registry takes the pushes.
# The registry lives on the network of the kind nodes from the start. Connecting a container to a second
# network later broke its published port on a GitHub runner.
docker network inspect "$network" >/dev/null 2>&1 || docker network create "$network" >/dev/null
# Create and start are two steps, so the id is known and the cleanup removes the container even if the start fails.
registry_id="$(docker create --name "$registry_name" --network "$network" -p 127.0.0.1::5000 "$(pinned registryImage)")"
docker start "$registry_id" >/dev/null
registry_port="$(docker port "$registry_id" 5000/tcp | head -1 | sed 's/.*://')"
push_base="127.0.0.1:$registry_port"
make --no-print-directory image IMAGE="$push_base/substrate-install:$substrate_tag" >"$logs/build-install.log" 2>&1 &
build_install=$!
make --no-print-directory image-registration REGISTRATION_IMAGE="$push_base/substrate-registration:$substrate_tag" >"$logs/build-registration.log" 2>&1 &
build_registration=$!
substrate_commit="$(sed -n 's/^ARG SUBSTRATE_COMMIT=//p' images/substrate-install/Dockerfile | head -1)"
build_samples() {
  local target
  if [ "${GATEWAY:-0}" != 1 ]; then
    docker build --tag "$push_base/counter:$substrate_tag" tests/integration/counter
    return
  fi
  for target in probe origin; do
    docker build --target "$target" --tag "$push_base/$target:$substrate_tag" --build-arg "SUBSTRATE_TAG=$substrate_tag" \
      --build-arg "SUBSTRATE_COMMIT=$substrate_commit" tests/integration/gateway || return 1
  done
}
build_samples >"$logs/build-samples.log" 2>&1 &
build_sample=$!

step "Create the kind cluster"
# The run does not own the cluster yet. If kind fails, it deletes nothing by name: a late collision with a cluster of
# the same name looks the same as a partial create. Kind removes what it created on a failure.
if ! "$kind_bin" create cluster --name "$cluster" --image "$(pinned kindNodeImage)" --config "$here/kind-config.yaml" --wait 180s >"$logs/kind.log" 2>&1; then
  tail -n 15 "$logs/kind.log" || true
  fail "kind did not create the cluster $cluster. The run deletes nothing by that name. If a container named $cluster-control-plane remains, remove it only if you can confirm this run created it."
fi
# The cluster is ours only if exactly one node container carries its label. Record that container.
nodes="$(cluster_node_ids)" || fail "kind created the cluster $cluster, but docker could not list its node. The run deletes nothing. Leave the cluster intact until you can verify node ownership."
[ -n "$nodes" ] && [ "$(printf '%s\n' "$nodes" | wc -l | tr -d ' ')" = 1 ] ||
  fail "kind created the cluster $cluster, but the label of the cluster does not name exactly one node container ($(printf '%s' "$nodes" | tr '\n' ' ')). The run deletes nothing. Leave the cluster intact unless you can confirm this run created every node."
node_id="$nodes"
cluster_created=1
node="$cluster-control-plane"
# gVisor needs proxy ARP on the node for pod-to-pod networking on loopback (hack/create-kind-cluster.sh).
docker exec "$node_id" sysctl -w net.ipv4.conf.all.proxy_arp=1 >/dev/null
docker exec "$node_id" sysctl -e -w net.ipv6.conf.all.proxy_ndp=1 >/dev/null

# Pods and atelet reach the registry by its address on the cluster network.
# atelet pulls the actor image itself over plain HTTP, and only for a private address.
registry_ip="$(docker inspect -f "{{(index .NetworkSettings.Networks \"$network\").IPAddress}}" "$registry_id")"
[ -n "$registry_ip" ] || fail "the registry has no address on the network $network"
docker exec "$node_id" mkdir -p "/etc/containerd/certs.d/$registry_ip:5000"
printf '[host."http://%s:5000"]\n' "$registry_ip" | docker exec -i "$node_id" tee "/etc/containerd/certs.d/$registry_ip:5000/hosts.toml" >/dev/null
cluster_base="$registry_ip:5000"

step "Wait for the builds and push the images"
wait "$build_install" || { tail -20 "$logs/build-install.log"; fail "the install image build failed"; }
wait "$build_registration" || { tail -20 "$logs/build-registration.log"; fail "the registration image build failed"; }
wait "$build_sample" || { tail -20 "$logs/build-samples.log"; fail "the sample image build failed"; }
digest_of() {
  local try
  for try in 1 2 3; do
    if docker push "$push_base/$1:$substrate_tag" >"$logs/push-$1.log" 2>&1; then
      cat "$logs/push-$1.log" >>"$logs/push.log"
      sed -n 's/.*digest: \(sha256:[0-9a-f]*\).*/\1/p' "$logs/push-$1.log" | tail -1
      return 0
    fi
    sleep 5
  done
  cat "$logs/push-$1.log" >>"$logs/push.log"
  { docker ps -a --filter "id=$registry_id"; docker port "$registry_id"; curl -sv -m 5 "http://$push_base/v2/"; docker logs --tail 5 "$registry_id"; } >>"$logs/push.log" 2>&1 || true
  # To stderr: the caller captures stdout.
  tail -20 "$logs/push.log" >&2
  fail "docker push of $1 failed three times" >&2
}
is_digest() { [[ "$1" =~ ^sha256:[0-9a-f]{64}$ ]]; }
install_digest="$(digest_of substrate-install)"
registration_digest="$(digest_of substrate-registration)"
is_digest "$install_digest" && is_digest "$registration_digest" || fail "a push gave no valid digest (see $logs/push.log)"
log "install $install_digest registration $registration_digest"
# Pushes a sample image and prints the reference that the nodes pull.
push_sample() {
  local digest
  # Bash does not apply errexit inside a command substitution, so the failure is passed on here.
  digest="$(digest_of "$1")" || exit 1
  is_digest "$digest" || fail "the push of $1 gave no valid digest (see $logs/push.log)" >&2
  printf '%s/%s@%s\n' "$cluster_base" "$1" "$digest"
}
if [ "${GATEWAY:-0}" = 1 ]; then
  probe_image="$(push_sample probe)"
  origin_image="$(push_sample origin)"
  log "probe $probe_image origin $origin_image"
else
  counter_image="$(push_sample counter)"
  log "counter $counter_image"
fi

# The tag of the counter build must be the release that the install image holds.
test "$(sed -n 's/^ARG SUBSTRATE_COMMIT=//p' tests/integration/counter/Dockerfile)" = "$(sed -n 's/^ARG SUBSTRATE_COMMIT=//p' images/substrate-install/Dockerfile | head -1)" ||
  fail "tests/integration/counter/Dockerfile pins another Substrate commit than images/substrate-install/Dockerfile"

grep -q "^  tag: ${substrate_tag}$" charts/substrate-workers/values.yaml || fail "charts/substrate-workers/values.yaml names another worker image tag than $substrate_tag"

# --- Storage -----------------------------------------------------------------

step "Deploy RustFS and create the snapshot bucket"
kubectl create namespace ate-system >/dev/null
# Test values only. The Secret lives in the cluster of this run and nowhere else.
kubectl -n ate-system create secret generic snapshot-store-keys \
  --from-literal=access-key-id=test-access-key --from-literal=secret-access-key=test-secret-key >/dev/null
# The roots of the egress gateway. ate-setup refuses an install while this ConfigMap is missing or holds no certificate.
# Two test CAs: the install starts with the first, and the rotation test adds the second. Nothing here is a real CA.
mkdir -p "$tmp/ca"
for n in 1 2; do
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=substrate-int-test-ca-$n" \
    -keyout "$tmp/ca/key$n.pem" -out "$tmp/ca/ca$n.pem" >/dev/null 2>&1 || fail "openssl made no test CA"
done
kubectl -n ate-system create configmap egress-roots --from-file=ca.crt="$tmp/ca/ca1.pem" >/dev/null
kubectl apply -f "$here/rustfs.yaml" >/dev/null
kubectl -n ate-system rollout status deployment/rustfs --timeout=300s >/dev/null
kubectl -n ate-system wait --for=condition=complete job/rustfs-bucket-init --timeout=300s >/dev/null

# --- Install -----------------------------------------------------------------

step "Install the control plane with the substrate-install chart"
kubectl create namespace "$release_ns" >/dev/null
kubectl label namespace "$release_ns" ate.dev/api-access=true >/dev/null
policy_values=()
[ "${POLICY_RELOAD:-0}${GATEWAY:-0}" = 00 ] || policy_values=(-f "$here/credential-provider-values.yaml")
install_chart() {
  helm upgrade --install substrate-install charts/substrate-install -n "$release_ns" \
    -f "$here/install-values.yaml" ${policy_values[@]+"${policy_values[@]}"} \
    --set "image.repository=$cluster_base/substrate-install" --set "image.digest=$install_digest" \
    --wait --wait-for-jobs --timeout 20m "$@"
}
first_values=()
if [ "${ROLES:-0}" = 1 ]; then
  printf 'config: {ateapi: {authz: {bootstrapOwners: "%s"}}}\n' \
    system:serviceaccount:ate-system:ate-client,system:serviceaccount:agent-a:agent-a-registration,system:serviceaccount:agent-b:agent-b-registration >"$tmp/old-owners.yaml"
  first_values=(-f "$tmp/old-owners.yaml")
fi
install_chart ${first_values[@]+"${first_values[@]}"} >"$logs/helm-install.log" 2>&1 || fail "the install did not finish (see the job logs)"
kubectl -n ate-system get pods >"$logs/pods-after-install.txt"

# One ready pod of ate-system by label, as JSON with its name, uid and restart count. It fails if there is not exactly one.
select_pod() {
  kubectl -n ate-system get pods -l "$1" -o json | jq -ce -f "$here/ready-pod.jq"
}
# True while the pod has the uid and the restart count that select_pod gave, and is not being deleted.
pod_unchanged() {
  local now
  now="$(kubectl -n ate-system get pod "$1" -o json | jq -c '{uid: .metadata.uid, deleting: (.metadata.deletionTimestamp != null), restarts: ([.status.containerStatuses[]?.restartCount] | add // 0)}')" || return 1
  [ "$now" = "{\"uid\":\"$2\",\"deleting\":false,\"restarts\":$3}" ]
}

# Picks the one provider pod and forwards its status page. Then policy_state, policy_is, set_policy and
# provider_unchanged work. $1 and $2 are the atespace and the namespace of the grant that the status must show.
watch_provider() {
  watched_atespace="$1" watched_namespace="$2"
  kubectl -n ate-system rollout status deployment/k8s-credential-provider --timeout=300s >/dev/null
  provider_json="$(select_pod app=k8s-credential-provider)" || fail "no single ready provider pod: $(kubectl -n ate-system get pods -l app=k8s-credential-provider --no-headers 2>&1 | tr '\n' ';')"
  provider="$(jq -r .name <<<"$provider_json")"
  provider_uid="$(jq -r .uid <<<"$provider_json")"
  provider_restarts="$(jq -r .restarts <<<"$provider_json")"
  provider_unchanged() { pod_unchanged "$provider" "$provider_uid" "$provider_restarts"; }
  # A random local port on the loopback of the host. The provider listens on the loopback of its pod only.
  kubectl -n ate-system port-forward "pod/$provider" :4040 >"$logs/provider-port-forward.log" 2>&1 &
  forward_pid=$!
  wait_for 60 "the port-forward to $provider" grep -q '^Forwarding from 127.0.0.1:' "$logs/provider-port-forward.log"
  provider_port="$(sed -n 's/^Forwarding from 127.0.0.1:\([0-9]*\) .*/\1/p' "$logs/provider-port-forward.log" | head -1)"
  policy_state() {
    curl -sf --max-time 5 "http://127.0.0.1:$provider_port/statusz?format=json" |
      jq -c --arg atespace "$watched_atespace" --arg namespace "$watched_namespace" -f "$here/policy-status.jq"
  }
  policy_is() { [ "$(policy_state 2>/dev/null)" = "{\"granted\":$1,\"error\":$2}" ]; }
  set_policy() {
    kubectl -n ate-system patch configmap k8s-credential-provider-namespace-policy --type merge \
      -p "$(jq -nc --arg policy "$1" '{data: {"namespace-policy.yaml": $policy}}')" >/dev/null
  }
}

if [ "${ROLES:-0}" != 1 ]; then
  step "Verify the native CA bundle of the egress gateway: mount, rotation and a malformed update"
  # This step checks what the kubelet projects into one gateway pod, and that the pod stays. It does not check what Envoy
  # trusts: the admin API of the gateway is not reachable from the test, so a rejection of a malformed bundle by Envoy is not asserted.
  kubectl -n ate-system rollout status deployment/atenet-egress --timeout=300s >/dev/null
  [ "$(kubectl -n ate-system get deployment atenet-egress -o json | jq -r '[.spec.template.spec.volumes[] | select(.name == "egress-upstream-ca") | .configMap.name] | first')" = egress-roots ] ||
    fail "the egress gateway does not mount the ConfigMap egress-roots"
  # One pod for the whole step. The filter fails if a rollout leaves more than one pod, or if the pod is not ready.
  gateway_json="$(select_pod app=atenet-egress)" || fail "no single ready gateway pod: $(kubectl -n ate-system get pods -l app=atenet-egress --no-headers 2>&1 | tr '\n' ';')"
  gateway="$(jq -r .name <<<"$gateway_json")"
  gateway_uid="$(jq -r .uid <<<"$gateway_json")"
  gateway_restarts="$(jq -r .restarts <<<"$gateway_json")"
  gateway_unchanged() { pod_unchanged "$gateway" "$gateway_uid" "$gateway_restarts"; }
  gateway_roots() { kubectl -n ate-system exec "pod/$gateway" -c envoy -- cat /run/egress-upstream-ca/ca-bundle.pem; }
  gateway_roots_are() { gateway_roots 2>/dev/null | cmp -s - "$1"; }
  gateway_roots_are "$tmp/ca/ca1.pem" || fail "the file in $gateway is not the CA bundle of the ConfigMap"
  log "gateway pod $gateway ($gateway_uid) holds the first CA bundle as a file"
  cat "$tmp/ca/ca1.pem" "$tmp/ca/ca2.pem" >"$tmp/ca/both.pem"
  rotated_at=$SECONDS
  kubectl -n ate-system create configmap egress-roots --from-file=ca.crt="$tmp/ca/both.pem" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  wait_for 300 "the file in $gateway holds the rotated CA bundle" gateway_roots_are "$tmp/ca/both.pem"
  log "the rotated file reached $gateway after $((SECONDS - rotated_at)) seconds"
  gateway_unchanged || fail "the gateway pod $gateway changed during the rotation"
  # ate-setup checks a bundle only at install time, so the kubelet projects a malformed one. Upstream says that a running
  # gateway keeps its previous roots. The test records the Envoy log and asserts only that the file arrives and the pod stays.
  printf 'not a certificate\n' >"$tmp/ca/bad.pem"
  kubectl -n ate-system create configmap egress-roots --from-file=ca.crt="$tmp/ca/bad.pem" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  wait_for 300 "the file in $gateway holds the malformed bundle" gateway_roots_are "$tmp/ca/bad.pem"
  sleep 10
  kubectl -n ate-system logs "pod/$gateway" -c envoy --tail=200 >"$logs/egress-malformed-bundle.log" 2>&1 || true
  gateway_unchanged || fail "the gateway pod $gateway restarted or was replaced after a malformed bundle"
  log "a malformed bundle reached the file of $gateway and left the pod alone. Envoy's reaction is in egress-malformed-bundle.log, not asserted"
  kubectl -n ate-system create configmap egress-roots --from-file=ca.crt="$tmp/ca/ca1.pem" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  wait_for 300 "the file in $gateway holds the first CA bundle again" gateway_roots_are "$tmp/ca/ca1.pem"
fi

if [ "${POLICY_RELOAD:-0}" = 1 ]; then
  step "Verify the credential provider policy reload: grant, malformed file and revoke on one pod"
  # Synthetic names only. This phase creates no Secret and sends no request, so no credential exists to log.
  # What it reads is the /statusz page of the provider, which reports the grants that it loaded, not their enforcement.
  # A read of the page makes the provider reread the file, so each time below covers the kubelet projection and the polling.
  # What it does not do: send a Resolve call through the gateway. The provider accepts only the identity of the gateway,
  # and the sample actor makes no request through it, so the refusal of a request is covered by the Go tests of the
  # release (make test-upstream-provider-reload) and not by this run.
  watch_provider policy-probe policy-probe-ns
  start_state="$(policy_state 2>&1)" || fail "the status page of the provider cannot show a policy: $start_state"
  [ "$start_state" = '{"granted":false,"error":false}' ] || fail "the provider starts with another policy than the empty one: $start_state"
  log "provider pod $provider ($provider_uid) starts with no grant for policy-probe"

  changed_at=$SECONDS
  set_policy $'policies:\n- atespace: policy-probe\n  allowedNamespaces: [policy-probe-ns]\n'
  wait_for 300 "the status page shows the grant of policy-probe/policy-probe-ns" policy_is true false
  log "grant: on the status page after $((SECONDS - changed_at)) seconds"
  provider_unchanged || fail "the provider pod $provider changed during the grant"

  changed_at=$SECONDS
  set_policy $'policies:\n- atespace: policy-probe\n  allowedNamespace: [policy-probe-ns]\n'
  wait_for 300 "the provider reports the malformed policy" policy_is true true
  log "malformed file: reported after $((SECONDS - changed_at)) seconds, and the status page still shows the previous grant"
  provider_unchanged || fail "the provider pod $provider changed after a malformed policy"

  changed_at=$SECONDS
  set_policy $'policies: []\n'
  wait_for 300 "the status page shows no grant and no error" policy_is false false
  log "revoke: gone from the status page after $((SECONDS - changed_at)) seconds"
  provider_unchanged || fail "the provider pod $provider changed during the revoke"
  kubectl -n ate-system logs "pod/$provider" --tail=200 >"$logs/provider.log" 2>&1 || true

  step "Done"
  log "Passed in $((SECONDS - started)) seconds. The snapshot steps are skipped in this mode."
  printf '%s\n' "${timings[@]}" >"$logs/timings.txt"
  exit 0
fi

step "Start the sample worker pool"
install_workers() {
  helm upgrade --install substrate-workers charts/substrate-workers -n harness-workers --create-namespace \
    -f "$here/workers-values.yaml" "$@" >>"$logs/helm-workers.log" 2>&1 || fail "the substrate-workers chart did not install"
}
# The policy takes a moment to become active, and pods that exist before it stay unpatched.
# So install it with no workers, verify it on a server-side dry run, then add the workers.
# kind does not enforce SELinux: the test verifies the patch, not that it fixes the hostPath.
install_workers --set workers.replicas=0
wait_for 120 "the SELinux policy patches a pod with the worker label" bash -c   'kubectl -n harness-workers run policy-probe --image=probe --dry-run=server -o json -l ate.dev/worker-pool=counter |
    jq -e ".spec.securityContext.seLinuxOptions.type == \"spc_t\""'
kubectl -n harness-workers run policy-probe --image=probe --dry-run=server -o json |
  jq -e '.spec.securityContext.seLinuxOptions == null' >/dev/null || fail "the SELinux policy patched a pod without the worker label"
install_workers
wait_for 600 "the worker pool is ready" kubectl -n harness-workers wait --for=condition=Ready pod --all --timeout=5s
test "$(kubectl -n harness-workers get pod -l ate.dev/worker-pool=counter -o json | jq '[.items[] | select(.spec.securityContext.seLinuxOptions.type == "spc_t")] | length')" = 2 ||
  fail "the worker pods do not carry spc_t"

# --- Actor -------------------------------------------------------------------

step "Extract kubectl-ate from the registration image"
cid="$(docker create "$push_base/substrate-registration:$substrate_tag")"
docker cp "$cid:/usr/local/bin/kubectl-ate" "$tmp/kubectl-ate" >/dev/null
docker rm "$cid" >/dev/null
export PATH="$tmp:$PATH"

install_actor() {
  helm upgrade --install substrate-actor charts/substrate-actor -n "$release_ns" "${actors_args[@]}" "$@" >>"$logs/helm-actor.log" 2>&1
}
install_registration() {
  helm upgrade --install substrate-registration charts/substrate-registration -n "$release_ns" "${actors_args[@]}" \
    --set "image.repository=$cluster_base/substrate-registration" --set "image.digest=$registration_digest" \
    --set waitSeconds=300 --set backoffLimit=0 --set job.annotations=null \
    --wait --wait-for-jobs --timeout 15m "$@" >>"$logs/helm-registration.log" 2>&1
}
# The operator release: the one bootstrap owner creates each atespace and makes one account its only owner.
# Each argument is <atespace>=<namespace>/<service account>. The atespace of the sample actor is always in the list.
install_operator() { apply_operator "$@" || fail "the operator release failed"; }
apply_operator() {
  local entry bindings="[]"
  for entry in "$sample_atespace=$release_ns/substrate-registration" "$@"; do
    bindings="$(jq -c --arg atespace "${entry%%=*}" --arg account "${entry#*=}" \
      '. + [{atespace: $atespace, role: "owner", members: ["user:system:serviceaccount:" + ($account | sub("/"; ":"))]}]' <<<"$bindings")"
  done
  helm upgrade --install operator-substrate-registration charts/substrate-registration -n ate-system \
    --set "image.repository=$cluster_base/substrate-registration" --set "image.digest=$registration_digest" \
    --set operator=true --set serviceAccount.name=substrate-operator --set backoffLimit=0 --set job.annotations=null --set-json "accessBindings=$bindings" \
    --wait --wait-for-jobs --timeout 10m >>"$logs/helm-operator.log" 2>&1
}
sample_atespace=harness
[ "${GATEWAY:-0}" != 1 ] || sample_atespace=egress
# Runs the registration Job again on the same inputs: delete the finished Job, apply the chart.
registration_job_log() {
  kubectl -n "$release_ns" logs -l app.kubernetes.io/part-of=substrate-registration --tail=-1
}
# The Job name is a hash of the inputs, so two runs on the same inputs share the label. Deleting a
# Job returns before its pods are gone. Wait for them, or the log of the old pod mixes into the new one.
rerun_registration() {
  kubectl -n "$release_ns" delete job -l app.kubernetes.io/part-of=substrate-registration --wait >/dev/null
  kubectl -n "$release_ns" wait pod -l app.kubernetes.io/part-of=substrate-registration --for=delete --timeout=120s >/dev/null
  install_registration "$@"
}

if [ "${GATEWAY:-0}" = 1 ]; then
  # shellcheck source=tests/integration/gateway.sh
  . "$here/gateway.sh"
  step "Done"
  log "Passed in $((SECONDS - started)) seconds. The snapshot steps are skipped in this mode."
  printf '%s\n' "${timings[@]}" >"$logs/timings.txt"
  exit 0
fi

if [ "${ROLES:-0}" = 1 ]; then
  # shellcheck source=tests/integration/roles.sh
  . "$here/roles.sh"
  step "Done"
  log "Passed in $((SECONDS - started)) seconds. The snapshot steps are skipped in this mode."
  printf '%s\n' "${timings[@]}" >"$logs/timings.txt"
  exit 0
fi

actors_args=(-f "$here/actors-values.yaml" --set "actors[0].image=$counter_image")

step "Register the sample actor with the substrate-registration chart"
install_actor || fail "the substrate-actor chart did not install"
install_operator
install_registration || { registration_job_log | tail -30; fail "the registration Job failed"; }
registration_job_log >"$logs/registration-run1.log"
grep -q "Create atespace" "$logs/registration-run1.log" && fail "the account of an agent created an atespace"
grep -q "Create actor harness/counter" "$logs/registration-run1.log" || fail "the first run did not create the actor"
grep -q "Create egress policy of harness/counter" "$logs/registration-run1.log" || fail "the first run did not create the egress policy"
grep -q "Registration done." "$logs/registration-run1.log" || fail "the Job did not end with Registration done."
refresh_token
ate get actor counter -a harness -o json >"$logs/actor-after-register.json"
ate get egress-policy counter -a harness -o json >"$logs/egress-after-register.json"
ate get actor-templates -a harness -o json >"$logs/templates-after-register.json"

step "Verify that the live egress policy matches the rules that the chart renders"
helm template substrate-actor charts/substrate-actor -n "$release_ns" "${actors_args[@]}" |
  awk '/^  egress-policy.json: \|/{f=1;next} f&&/^    /{sub(/^    /,"");print;next} f{exit}' >"$tmp/rendered-egress.json"
[ -s "$tmp/rendered-egress.json" ] || fail "the chart rendered no egress policy"
live_rules="$(ate get egress-policy counter -a harness -o json | jq -S -c '.rules // []')"
chart_rules="$(jq -S -c '.rules // []' "$tmp/rendered-egress.json")"
log "live:  $live_rules"
log "chart: $chart_rules"
[ "$live_rules" = "$chart_rules" ] || fail "the live egress rules differ from the rendered rules: the Job would update the policy on every run"

step "Check that the actor starts"
actor_settled() { case "$(actor_state)" in ACTOR_STATE_SUSPENDED | ACTOR_STATE_RUNNING) return 0 ;; *) return 1 ;; esac; }
wait_for 300 "the registered actor settles" actor_settled
log "state after registration: $(actor_state)"
if actor_is ACTOR_STATE_SUSPENDED; then
  ate resume actor counter -a harness >"$logs/resume1.log" 2>&1 || { cat "$logs/resume1.log"; fail "kubectl ate resume failed"; }
fi
wait_for 300 "the actor is RUNNING" actor_is ACTOR_STATE_RUNNING
log "worker of the actor: $(ate get actor counter -a harness -o json | jq -c '.status')"
start_proxy
counters >/dev/null
counters >/dev/null
last_counters="$(counters)"
[ -n "$last_counters" ] || { tail -3 "$logs/counter-raw.txt" "$logs/proxy.log"; fail "the counter gave no answer"; }
log "counters before the first suspend: $last_counters"

step "Check that the actor suspends"
ate suspend actor counter -a harness --mode=sync >"$logs/suspend1.log" 2>&1 || { cat "$logs/suspend1.log"; fail "kubectl ate suspend failed"; }
wait_for 300 "the actor is SUSPENDED" actor_is ACTOR_STATE_SUSPENDED

step "List the snapshot objects in RustFS"
snapshot_objects() {
  kubectl -n ate-system delete job snapshot-list --ignore-not-found >/dev/null
  kubectl apply -f "$here/snapshot-list.yaml" >/dev/null
  kubectl -n ate-system wait --for=condition=complete job/snapshot-list --timeout=120s >/dev/null
  kubectl -n ate-system logs job/snapshot-list
}
snapshot_objects >"$logs/snapshot-objects.txt"
cat "$logs/snapshot-objects.txt"
largest="$(awk '{ if ($1 > m) m = $1 } END { print m + 0 }' "$logs/snapshot-objects.txt")"
parts="$(grep -cE -- '-[0-9]+"?\s' "$logs/snapshot-objects.txt" || true)"
log "RustFS holds $(wc -l <"$logs/snapshot-objects.txt") snapshot objects. The largest has $largest bytes. Objects with a multipart ETag: $parts"
[ "$parts" -ge 1 ] || fail "no snapshot object has a multipart ETag"
# The ETag of a multipart object ends in -<number of parts>.
max_parts="$(sed -n 's/.*-\([0-9]\+\)"[[:space:]].*/\1/p' "$logs/snapshot-objects.txt" | sort -n | tail -1)"
log "the largest part count is ${max_parts:-0}"
[ "${max_parts:-0}" -gt 1 ] || fail "the multipart upload had only one part"
[ "$largest" -ge 134217728 ] || fail "no snapshot object reached 128 MiB, so the multipart upload path did not run"

step "Check that the actor resumes"
# Counts the snapshot downloads of 128 MiB or more in the logs of atelet.
big_downloads() {
  local pod
  for pod in $(kubectl -n ate-system get pods -l app=atelet -o name); do
    kubectl -n ate-system logs "$pod" --all-containers --tail=-1 2>/dev/null
  done | sed -n 's/.*"Decompressed zstd download".*"logical_bytes":\([0-9]*\).*/\1/p' | awk '$1 >= 134217728' | wc -l
}
downloads_before="$(big_downloads)"
# A revert drops the node-local snapshot, so the next resume must read the snapshot from RustFS.
# A refused revert fails the test: the resume could then come from the local copy.
ate revert actor counter -a harness >"$logs/revert1.log" 2>&1 || { cat "$logs/revert1.log"; fail "kubectl ate revert was refused, so the resume would not read RustFS"; }
actor_is ACTOR_STATE_SUSPENDED || fail "the actor is not SUSPENDED after the revert"
ate resume actor counter -a harness >"$logs/resume2.log" 2>&1 || { cat "$logs/resume2.log"; fail "kubectl ate resume failed"; }
wait_for 300 "the actor is RUNNING again" actor_is ACTOR_STATE_RUNNING
expect_continued "$last_counters"
last_counters="$(counters)"
# The restore must have downloaded the snapshot from the object store.
downloads_after="$(big_downloads)"
log "snapshot downloads of 128 MiB or more: $downloads_before before the revert, $downloads_after after the resume"
[ "$downloads_after" -gt "$downloads_before" ] || fail "atelet did not download the snapshot from RustFS on the resume"
ate suspend actor counter -a harness --mode=sync >"$logs/suspend2.log" 2>&1 || fail "the second suspend failed"
wait_for 300 "the actor is SUSPENDED again" actor_is ACTOR_STATE_SUSPENDED
log "the actor ran, suspended, resumed and suspended again"

# --- Idempotency -------------------------------------------------------------

# What a rerun of the install must leave alone: the revision of each workload,
# the identity and the restarts of each control plane pod, and the secrets.
fingerprint() {
  {
    kubectl -n ate-system get deploy,ds,sts -o json | jq -S '[.items[] | {kind, name: .metadata.name, generation: .metadata.generation}]'
    kubectl -n ate-system get pods -o json | jq -S '[.items[] | {name: .metadata.name, uid: .metadata.uid, restarts: ([.status.containerStatuses[]?.restartCount] | add)}]'
    kubectl -n ate-system get secrets -o json | jq -S '[.items[] | {name: .metadata.name, uid: .metadata.uid, data: (.data | tojson)}]'
    kubectl get crd -o json | jq -S '[.items[] | select(.spec.group | endswith("ate.dev")) | {name: .metadata.name, generation: .metadata.generation}]'
  } | sha256sum | cut -d' ' -f1
}

step "Run the install Job again and verify that nothing changes"
before="$(fingerprint)"
kubectl -n "$release_ns" delete job -l app.kubernetes.io/part-of=substrate-install --wait >/dev/null
install_chart >>"$logs/helm-install.log" 2>&1 || fail "the second install did not finish"
after="$(fingerprint)"
kubectl -n "$release_ns" logs -l app.kubernetes.io/part-of=substrate-install --all-containers --tail=-1 >"$logs/install-run2.log" 2>&1 || true
[ "$before" = "$after" ] || fail "the second install changed the control plane (before $before, after $after)"
log "control plane unchanged: $after"

step "Run the registration Job again and verify that nothing changes"
ate get actor counter -a harness -o json | jq -S . >"$tmp/actor-before.json"
ate get egress-policy counter -a harness -o json | jq -S . >"$tmp/egress-before.json"
ate get actor-templates -a harness -o json | jq -S . >"$tmp/templates-before.json"
rerun_registration || { registration_job_log | tail -30; fail "the second registration failed"; }
registration_job_log >"$logs/registration-run2.log"
if grep -E "^(Create|Update|Delete|Move)" "$logs/registration-run2.log"; then fail "the second registration run changed something"; fi
grep -q "Actor harness/counter is current" "$logs/registration-run2.log" || fail "the second run did not report the actor as current"
ate get actor counter -a harness -o json | jq -S . | diff - "$tmp/actor-before.json" >/dev/null || fail "the actor changed on the second run"
ate get egress-policy counter -a harness -o json | jq -S . | diff - "$tmp/egress-before.json" >/dev/null || fail "the egress policy changed on the second run"
ate get actor-templates -a harness -o json | jq -S . | diff - "$tmp/templates-before.json" >/dev/null || fail "the templates changed on the second run"
log "actor, egress policy and templates are the same after the second run"

# --- Template swap -----------------------------------------------------------

step "Change the template and verify that a suspended actor moves in place"
uid_before="$(ate get actor counter -a harness -o json | jq -r '.metadata.uid')"
template_before="$(ate get actor counter -a harness -o json | jq -r '.actorTemplate.name')"
actors_args+=(--set "actors[0].env.GREETING=second")
install_actor
rerun_registration || { registration_job_log | tail -30; fail "the template swap failed"; }
registration_job_log >"$logs/registration-swap.log"
grep -q "in place" "$logs/registration-swap.log" || fail "the swap did not update the actor in place"
template_after="$(ate get actor counter -a harness -o json | jq -r '.actorTemplate.name')"
uid_after="$(ate get actor counter -a harness -o json | jq -r '.metadata.uid')"
[ "$template_before" != "$template_after" ] || fail "the actor still uses $template_before"
[ "$uid_before" = "$uid_after" ] || fail "the actor was recreated: its uid changed"
actor_is ACTOR_STATE_SUSPENDED || fail "the actor is not SUSPENDED after the swap"
ate resume actor counter -a harness >/dev/null
wait_for 300 "the actor with the new template is RUNNING" actor_is ACTOR_STATE_RUNNING
# A new template is a new process on a new root filesystem, so those counters start again. The identity of the actor
# and its durable directory stay.
swapped_counters="$(counters)"
set -- $last_counters
[ "$swapped_counters" = "1 $(($2 + 1)) 1" ] || fail "the counters after the swap are '$swapped_counters', expected '1 $(($2 + 1)) 1': only the durable directory continues"
log "after the swap only the counter in the durable directory continues: $last_counters -> $swapped_counters"
last_counters="$(counters)"
log "the actor moved from $template_before to $template_after, kept its uid and runs"

step "Verify that a running actor is left alone and the Job fails"
actors_args+=(--set "actors[0].env.GREETING=third")
install_actor
if rerun_registration; then fail "the registration Job passed with a running actor"; fi
registration_job_log >"$logs/registration-busy.log"
grep -q "is busy" "$logs/registration-busy.log" || fail "the Job did not report the busy actor"
ate suspend actor counter -a harness --mode=sync >/dev/null
wait_for 300 "the actor is SUSPENDED" actor_is ACTOR_STATE_SUSPENDED
rerun_registration || { registration_job_log | tail -30; fail "the registration after the suspend failed"; }
# Read the log into a file first. "grep -q" in a pipe exits at the first match, kubectl then gets
# SIGPIPE, and pipefail fails the line although the text was found.
registration_job_log >"$logs/registration-moved.log"
grep -q "in place" "$logs/registration-moved.log" || fail "the actor did not move after it suspended"

step "Change the egress rules only and verify that the policy updates in place"
uid_before="$(ate get actor counter -a harness -o json | jq -r '.metadata.uid')"
actors_args+=(--set "actors[0].egress[0].hostnames[0]=example.net")
install_actor
rerun_registration || { registration_job_log | tail -30; fail "the egress update failed"; }
registration_job_log >"$logs/registration-egress.log"
grep -q "Update egress policy of harness/counter" "$logs/registration-egress.log" || fail "the Job did not update the egress policy"
grep -q "Create actor" "$logs/registration-egress.log" && fail "an egress change recreated the actor"
[ "$uid_before" = "$(ate get actor counter -a harness -o json | jq -r '.metadata.uid')" ] || fail "an egress change recreated the actor"
rerun_registration
registration_job_log >"$logs/registration-rerun.log"
if grep -E "^(Create|Update|Delete|Move)" "$logs/registration-rerun.log"; then fail "a rerun after the egress update changed something"; fi

step "Verify that the requests of the cluster fit the CI runner"
# A GitHub runner has 4 vCPU. All pods of the harness at its fullest, the control plane, the
# database and the workers, must request no more than that, or a
# pod stays Pending. The node of a larger host reports a larger allocatable value, so the check
# compares with the runner, not with the node.
runner_cpu_millis="${RUNNER_CPU_MILLIS:-4000}"
requested="$(kubectl get pods -A -o json | jq '
  def millis: if . == null then 0 elif endswith("m") then (.[:-1] | tonumber) else (tonumber * 1000) end;
  [.items[] | select(.status.phase != "Succeeded" and .status.phase != "Failed")
   | ([.spec.containers[].resources.requests.cpu | millis] | add // 0)
     + ([.spec.initContainers[]? | select(.restartPolicy == "Always") | .resources.requests.cpu | millis] | add // 0)] | add')"
kubectl describe node "$node" | sed -n '/^Allocatable:/,/^System Info:/p;/^Allocated resources:/,/^Events:/p' >"$logs/node-requests.txt"
log "CPU requested by all pods: ${requested}m of ${runner_cpu_millis}m on a runner (node allocatable: $(kubectl get node "$node" -o jsonpath='{.status.allocatable.cpu}') CPU, $(kubectl get node "$node" -o jsonpath='{.status.allocatable.memory}'))"
grep -A4 'Resource *Requests' "$logs/node-requests.txt" | sed 's/^/  /'
[ "$requested" -le "$runner_cpu_millis" ] || fail "the pods request ${requested}m CPU, more than the ${runner_cpu_millis}m of a CI runner"

# shellcheck source=tests/integration/roles.sh
. "$here/roles.sh"

step "Done"
log "Passed in $((SECONDS - started)) seconds."
printf '%s\n' "${timings[@]}" >"$logs/timings.txt"
