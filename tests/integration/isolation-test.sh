#!/usr/bin/env bash
# Verifies, with mocked tools, that tests/integration/run.sh never deletes a cluster or a container that it
# did not create. It runs the real run.sh with fake docker, kind, kubectl, helm, jq, curl, openssl and make
# programs first on the PATH. The fake programs record each call and touch nothing. No Docker daemon and no
# cluster is used, so the test is safe to run beside other containers.
#
# Why a script: the subject is a shell script that calls other programs. The only way to see which calls it
# makes is to put recording programs in front of it.
set -euo pipefail

cd "$(dirname "$0")/../.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
bin="$work/bin"
mkdir -p "$bin"
calls="$work/calls.txt"

# A fake tool records its name and arguments. The FAKE_* variables decide what the fake docker and kind answer:
#   FAKE_CLUSTER, FAKE_REGISTRY  a cluster label or a container name that exists before the run
#   FAKE_PS_FAILS                label or name: that kind of docker ps fails. all: every docker ps fails.
#                                after-create: the label lookups after kind created the cluster fail.
#                                cleanup: the label lookups from the second one after the create fail.
#   FAKE_CREATE_FAILS, FAKE_START_FAILS  docker create or docker start of the registry fails
#   FAKE_KIND_CREATE_OK          kind create succeeds. Without it, kind create fails.
#   FAKE_LATE_NODES              node ids that the label shows after a kind create that failed (a late collision)
#   FAKE_NODES_CAPTURE           node ids that the label shows after a kind create that succeeded: the first lookup
#   FAKE_NODES_CLEANUP           the same for the later lookups. If unset, they show FAKE_NODES_CAPTURE.
#   FAKE_REGISTRY_IP             the address of the registry. Without it, the run fails right after kind create.
#   FAKE_PUSH_FAILS              docker push of this image fails
#   FAKE_PUSH_DIGEST             the digest that docker push reports
for tool in kubectl helm jq curl openssl make sleep; do
  printf '#!/bin/sh\necho "%s $*" >>"$CALLS"\n' "$tool" >"$bin/$tool"
done
cat >"$bin/docker" <<'EOF'
#!/bin/sh
echo "docker $*" >>"$CALLS"
ids() { for id in "$@"; do echo "$id"; done; }
case "$1" in
  ps)
    case "$*" in *label=io.x-k8s.kind.cluster=*) kind=label ;; *) kind=name ;; esac
    case "$FAKE_PS_FAILS" in all | "$kind") exit 1 ;; esac
    if [ "$kind" = name ]; then
      case "$*" in *"name=^/$FAKE_REGISTRY\$") [ -z "$FAKE_REGISTRY" ] || echo existing-registry-id ;; esac
    elif [ -f "$STATE/kind-created" ]; then
      n=$(($(cat "$STATE/count" 2>/dev/null || echo 0) + 1))
      echo "$n" >"$STATE/count"
      [ "$FAKE_PS_FAILS" != after-create ] || exit 1
      [ "$FAKE_PS_FAILS" != cleanup ] || [ "$n" -lt 2 ] || exit 1
      if [ "$n" = 1 ]; then ids $FAKE_NODES_CAPTURE; else ids ${FAKE_NODES_CLEANUP-$FAKE_NODES_CAPTURE}; fi
    elif [ -f "$STATE/kind-called" ]; then
      ids $FAKE_LATE_NODES
    else
      case "$*" in *"label=io.x-k8s.kind.cluster=$FAKE_CLUSTER") [ -z "$FAKE_CLUSTER" ] || echo existing-node-id ;; esac
    fi ;;
  create) [ -z "$FAKE_CREATE_FAILS" ] || exit 1; echo fake-registry-id ;;
  start) [ -z "$FAKE_START_FAILS" ] || exit 1 ;;
  port) echo "127.0.0.1:5001" ;;
  inspect) echo "$FAKE_REGISTRY_IP" ;;
  exec) [ "$2" != -i ] || cat >/dev/null ;;
  push)
    case "$2" in *"/$FAKE_PUSH_FAILS:"*) exit 1 ;; esac
    echo "tag: digest: $FAKE_PUSH_DIGEST size: 1" ;;
esac
exit 0
EOF
cat >"$bin/kind" <<'EOF'
#!/bin/sh
echo "kind $*" >>"$CALLS"
case "$1" in
  create)
    touch "$STATE/kind-called"
    [ -n "$FAKE_KIND_CREATE_OK" ] || exit 1
    touch "$STATE/kind-created" ;;
esac
exit 0
EOF
chmod +x "$bin"/*

failures=0
runs=0
out="$work/out.txt"

# run <name> <VAR=value>... : runs run.sh with the fake tools. It must exit with a failure, because every
# scenario ends at a refusal or at a forced failure and none can reach the real work.
run() {
  local name="$1"
  shift
  runs=$((runs + 1))
  mkdir "$work/state-$runs"
  : >"$calls"
  if env -i PATH="$bin:$PATH" HOME="$work" TMPDIR="$work" CALLS="$calls" STATE="$work/state-$runs" KIND="$bin/kind" \
    FAKE_CLUSTER= FAKE_REGISTRY= FAKE_PS_FAILS= FAKE_CREATE_FAILS= FAKE_START_FAILS= FAKE_KIND_CREATE_OK= \
    FAKE_LATE_NODES= FAKE_NODES_CAPTURE= FAKE_REGISTRY_IP= FAKE_PUSH_FAILS= FAKE_PUSH_DIGEST= "$@" \
    bash tests/integration/run.sh >"$out" 2>&1; then
    echo "FAIL $name: run.sh succeeded"
    failures=$((failures + 1))
  fi
}
check() {
  local name="$1" what="$2"
  shift 2
  if ! "$@"; then
    echo "FAIL $name: $what"
    sed 's/^/    call: /' "$calls"
    sed 's/^/    out: /' "$out" | tail -8
    failures=$((failures + 1))
  fi
}
called() { grep -Eq -- "$1" "$calls"; }
not_called() { ! grep -Eq -- "$1" "$calls"; }
not() { ! "$@"; }
said() { grep -Eq -- "$1" "$out"; }
only_lists_containers() { ! grep -Ev '^docker ps ' "$calls"; }
nothing_deleted() { not_called '^docker rm|^kind delete'; }

# --- A name in use: refuse, delete nothing, and make no call except the lookup ---

n=refuse-existing-cluster
run $n FAKE_CLUSTER=substrate-int
check $n 'no refusal message' said 'a kind cluster named substrate-int already exists'
check $n 'a call other than a lookup' only_lists_containers

n=refuse-existing-registry
run $n FAKE_REGISTRY=substrate-int-registry
check $n 'no refusal message' said 'a container named substrate-int-registry already exists'
check $n 'a call other than a lookup' only_lists_containers

n=refuse-existing-cluster-with-keep
run $n FAKE_CLUSTER=substrate-int KEEP_CLUSTER=1
check $n 'no refusal message' said 'a kind cluster named substrate-int already exists'
check $n 'a call other than a lookup' only_lists_containers

n=refuse-existing-registry-with-keep
run $n FAKE_REGISTRY=substrate-int-registry KEEP_CLUSTER=1
check $n 'no refusal message' said 'a container named substrate-int-registry already exists'
check $n 'a call other than a lookup' only_lists_containers

n=refuse-overridden-name
run $n KIND_CLUSTER_NAME=mine FAKE_CLUSTER=mine
check $n 'no refusal message' said 'a kind cluster named mine already exists'
check $n 'a call other than a lookup' only_lists_containers
run $n KIND_CLUSTER_NAME=mine FAKE_REGISTRY=mine-registry
check $n 'no refusal message for the registry' said 'a container named mine-registry already exists'
check $n 'a call other than a lookup' only_lists_containers

n=refuse-policy-name
run $n POLICY_RELOAD=1 FAKE_CLUSTER=substrate-int-policy
check $n 'no refusal message' said 'a kind cluster named substrate-int-policy already exists'
check $n 'a call other than a lookup' only_lists_containers

n=refuse-invalid-name
run $n KIND_CLUSTER_NAME='Bad;name'
check $n 'no refusal message' said 'is not a valid cluster name'
check $n 'a call was made' test ! -s "$calls"

# --- A failed lookup is not an empty answer: refuse, delete nothing, and make no call except the lookup ---

n=refuse-failed-cluster-lookup
run $n FAKE_PS_FAILS=label
check $n 'no refusal message' said 'docker could not list the containers, so the run cannot tell that the cluster name substrate-int is free'
check $n 'a call other than a lookup' only_lists_containers

n=refuse-failed-registry-lookup
run $n FAKE_PS_FAILS=name
check $n 'no refusal message' said 'docker could not list the containers, so the run cannot tell that the name substrate-int-registry is free'
check $n 'a call other than a lookup' only_lists_containers

n=refuse-failed-lookup-with-keep
run $n FAKE_PS_FAILS=all KEEP_CLUSTER=1
check $n 'no refusal message' said 'docker could not list the containers'
check $n 'a call other than a lookup' only_lists_containers

# --- The two modes use different names, so one does not collide with the other ---

n=policy-run-ignores-ordinary-names
run $n POLICY_RELOAD=1 FAKE_CLUSTER=substrate-int FAKE_REGISTRY=substrate-int-registry FAKE_CREATE_FAILS=1
check $n 'the run refused although only the ordinary names exist' not said 'already exists'
check $n 'the run did not use the policy registry name' called 'docker create --name substrate-int-policy-registry '
check $n 'a delete call for something that is not ours' nothing_deleted

n=ordinary-run-ignores-policy-names
run $n FAKE_CLUSTER=substrate-int-policy FAKE_REGISTRY=substrate-int-policy-registry FAKE_CREATE_FAILS=1
check $n 'the run refused although only the policy names exist' not said 'already exists'
check $n 'the run did not use the ordinary registry name' called 'docker create --name substrate-int-registry '
check $n 'a delete call for something that is not ours' nothing_deleted

# --- Early failure: nothing was created, so nothing is deleted ---

n=early-failure-deletes-nothing
run $n FAKE_CREATE_FAILS=1 FAKE_CLUSTER=other FAKE_REGISTRY=other-registry
check $n 'a delete call before anything was created' nothing_deleted

# --- Failure after the registry exists: remove it by its id, never by its name, and do not touch kind ---

n=failed-start-removes-only-the-registry-id
run $n FAKE_START_FAILS=1
check $n 'the registry was not removed by id' called '^docker rm -f fake-registry-id$'
check $n 'a delete by name' not_called '^docker rm -f substrate-int-registry'
check $n 'kind was called' not_called '^kind '

# --- kind create fails: the cluster is not ours, so no delete and no diagnosis by its name ---

n=failed-create-deletes-no-cluster
run $n
check $n 'the registry was not removed by id' called '^docker rm -f fake-registry-id$'
check $n 'a cluster was deleted after a failed create' not_called '^kind delete'
check $n 'the failed create was diagnosed in a cluster' not_called '^kubectl '
check $n 'the run used a node that it never recorded' not_called '^docker exec'
check $n 'no message about the residual node' said 'kind did not create the cluster substrate-int.*deletes nothing by that name.*substrate-int-control-plane'
check $n 'missing ownership warning' said 'remove it only if you can confirm this run created it'

n=late-collision-after-failed-create
run $n FAKE_LATE_NODES=somebody-elses-node
check $n 'a cluster was deleted after a late collision' not_called '^kind delete'
check $n 'the late cluster was diagnosed' not_called '^kubectl '
check $n 'the registry was not removed by id' called '^docker rm -f fake-registry-id$'

# --- kind create succeeds, but the run cannot tell that the node is its own: delete nothing ---

n=failed-lookup-after-create
run $n FAKE_KIND_CREATE_OK=1 FAKE_NODES_CAPTURE=fake-node-1 FAKE_PS_FAILS=after-create
check $n 'no message about the failed lookup' said 'kind created the cluster substrate-int, but docker could not list its node'
check $n 'a cluster was deleted without its node recorded' not_called '^kind delete'
check $n 'the cluster was diagnosed without being owned' not_called '^kubectl '
check $n 'the registry was not removed by id' called '^docker rm -f fake-registry-id$'

n=late-collision-two-nodes
run $n FAKE_KIND_CREATE_OK=1 FAKE_NODES_CAPTURE="fake-node-1 somebody-elses-node"
check $n 'no message about two nodes' said 'does not name exactly one node container'
check $n 'a cluster was deleted although two nodes carry the label' not_called '^kind delete'
check $n 'the cluster was diagnosed without being owned' not_called '^kubectl '

n=no-node-after-create
run $n FAKE_KIND_CREATE_OK=1 FAKE_NODES_CAPTURE=
check $n 'no message about the missing node' said 'does not name exactly one node container'
check $n 'a cluster was deleted without a node' not_called '^kind delete'

# --- kind create succeeds, then a later step fails: delete the cluster, once its node is verified ---

n=error-after-create-deletes-the-verified-cluster
run $n FAKE_KIND_CREATE_OK=1 FAKE_NODES_CAPTURE=fake-node-1
check $n 'the cluster was not deleted by name' called '^kind delete cluster --name substrate-int$'
check $n 'the registry was not removed by id' called '^docker rm -f fake-registry-id$'
check $n 'the run did not use the recorded node id' called '^docker exec fake-node-1 sysctl'
check $n 'the failure was not diagnosed' called '^kubectl get pods'
check $n 'a delete by registry name' not_called '^docker rm -f substrate-int-registry'

n=policy-run-deletes-its-own-cluster
run $n POLICY_RELOAD=1 FAKE_KIND_CREATE_OK=1 FAKE_NODES_CAPTURE=fake-node-1
check $n 'the policy cluster was not deleted' called '^kind delete cluster --name substrate-int-policy$'
check $n 'the ordinary cluster was deleted' not_called '^kind delete cluster --name substrate-int$'

n=replacement-node-is-not-deleted
run $n FAKE_KIND_CREATE_OK=1 FAKE_NODES_CAPTURE=fake-node-1 FAKE_NODES_CLEANUP=replacement-node
check $n 'a replacement cluster was deleted' not_called '^kind delete'
check $n 'no message about the skipped deletion' said 'Did not delete the cluster substrate-int'
check $n 'the registry was not removed by id' called '^docker rm -f fake-registry-id$'

n=extra-node-is-not-deleted
run $n FAKE_KIND_CREATE_OK=1 FAKE_NODES_CAPTURE=fake-node-1 FAKE_NODES_CLEANUP="fake-node-1 another-node"
check $n 'a cluster with another node was deleted' not_called '^kind delete'
check $n 'no message about the skipped deletion' said 'Did not delete the cluster substrate-int'

n=failed-lookup-at-cleanup
run $n FAKE_KIND_CREATE_OK=1 FAKE_NODES_CAPTURE=fake-node-1 FAKE_PS_FAILS=cleanup
check $n 'a cluster was deleted although the lookup failed' not_called '^kind delete'
check $n 'no message about the skipped deletion' said 'Did not delete the cluster substrate-int'
check $n 'the registry was not removed by id' called '^docker rm -f fake-registry-id$'

# --- KEEP_CLUSTER=1 keeps what the run created, and names only that ---

n=keep-after-create
run $n KEEP_CLUSTER=1 FAKE_KIND_CREATE_OK=1 FAKE_NODES_CAPTURE=fake-node-1
check $n 'a delete call with KEEP_CLUSTER=1' nothing_deleted
check $n 'no message about what was kept' said 'Kept what this run created: the cluster substrate-int, the registry substrate-int-registry, /'

n=keep-after-failed-create
run $n KEEP_CLUSTER=1
check $n 'a delete call with KEEP_CLUSTER=1' nothing_deleted
check $n 'the registry is not named' said 'Kept what this run created: the registry substrate-int-registry, /'
check $n 'the message names a cluster that was not created' not said 'the cluster substrate-int,'

n=keep-early-failure-names-nothing
run $n KEEP_CLUSTER=1 FAKE_CREATE_FAILS=1
check $n 'the message names a cluster or a registry that was not created' not said 'the (cluster|registry) substrate-int'

# --- The gateway run saves no pod log, which could hold its credential ---

n=ordinary-failure-reads-pod-logs
run $n FAKE_KIND_CREATE_OK=1 FAKE_NODES_CAPTURE=fake-node-1
check $n 'the pod logs were not diagnosed' called '^kubectl -n ate-system get pods -o name'

n=gateway-failure-reads-no-pod-logs
run $n GATEWAY=1 FAKE_KIND_CREATE_OK=1 FAKE_NODES_CAPTURE=fake-node-1
check $n 'the failure was not diagnosed' called '^kubectl get pods'
check $n 'the pod logs were read' not_called '^kubectl -n ate-system (get pods -o name|logs)'

# --- A push that fails or gives a bad digest stops the run ---

good=sha256:$(printf '%064d' 0)
pushing=(GATEWAY=1 FAKE_KIND_CREATE_OK=1 FAKE_NODES_CAPTURE=fake-node-1 FAKE_REGISTRY_IP=10.0.0.2)

n=failed-sample-push-stops-the-run
run $n "${pushing[@]}" FAKE_PUSH_DIGEST="$good" FAKE_PUSH_FAILS=probe
check $n 'no message about the failed push' said 'FAIL: docker push of probe failed three times'
check $n 'the run continued' not_called '^kubectl create namespace'

n=short-digest-stops-the-run
run $n "${pushing[@]}" FAKE_PUSH_DIGEST=sha256:abc
check $n 'no message about the digest' said 'a push gave no valid digest'
check $n 'the run continued' not_called '^kubectl create namespace'

if [ "$failures" -ne 0 ]; then
  echo "isolation test: $failures check(s) failed"
  exit 1
fi
echo "isolation test: $runs runs. run.sh deletes only what it created, and it refuses names in use and failed lookups"
