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

# A fake tool records its name and arguments. The FAKE_* variables decide what the fake docker and kind answer.
for tool in kubectl helm jq curl openssl make; do
  printf '#!/bin/sh\necho "%s $*" >>"$CALLS"\n' "$tool" >"$bin/$tool"
done
cat >"$bin/docker" <<'EOF'
#!/bin/sh
echo "docker $*" >>"$CALLS"
case "$1" in
  ps)
    case "$*" in
      *"label=io.x-k8s.kind.cluster=$FAKE_CLUSTER") [ -z "$FAKE_CLUSTER" ] || echo existing-node-id ;;
      *"name=^/$FAKE_REGISTRY\$") [ -z "$FAKE_REGISTRY" ] || echo existing-registry-id ;;
    esac ;;
  create) [ -z "$FAKE_CREATE_FAILS" ] || exit 1; echo fake-registry-id ;;
  start) [ -z "$FAKE_START_FAILS" ] || exit 1 ;;
  port) echo "127.0.0.1:5001" ;;
esac
exit 0
EOF
cat >"$bin/kind" <<'EOF'
#!/bin/sh
echo "kind $*" >>"$CALLS"
case "$1" in
  create) exit 1 ;;
esac
exit 0
EOF
chmod +x "$bin"/*

failures=0
out="$work/out.txt"

# run <name> <VAR=value>... : runs run.sh with the fake tools. It must exit with a failure, because every
# scenario ends at a refusal or at a forced failure and none can reach the real work.
run() {
  local name="$1"
  shift
  : >"$calls"
  if env -i PATH="$bin:$PATH" HOME="$work" TMPDIR="$work" CALLS="$calls" KIND="$bin/kind" \
    FAKE_CLUSTER= FAKE_REGISTRY= FAKE_CREATE_FAILS= FAKE_START_FAILS= "$@" \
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

# --- The two modes use different names, so one does not collide with the other ---

n=policy-run-ignores-ordinary-names
run $n POLICY_RELOAD=1 FAKE_CLUSTER=substrate-int FAKE_REGISTRY=substrate-int-registry FAKE_CREATE_FAILS=1
check $n 'the run refused although only the ordinary names exist' not said 'already exists'
check $n 'the run did not use the policy registry name' called 'docker create --name substrate-int-policy-registry '
check $n 'a delete call for something that is not ours' not_called '^docker rm|^kind delete'

n=ordinary-run-ignores-policy-names
run $n FAKE_CLUSTER=substrate-int-policy FAKE_REGISTRY=substrate-int-policy-registry FAKE_CREATE_FAILS=1
check $n 'the run refused although only the policy names exist' not said 'already exists'
check $n 'the run did not use the ordinary registry name' called 'docker create --name substrate-int-registry '
check $n 'a delete call for something that is not ours' not_called '^docker rm|^kind delete'

# --- Early failure: nothing was created, so nothing is deleted ---

n=early-failure-deletes-nothing
run $n FAKE_CREATE_FAILS=1 FAKE_CLUSTER=other FAKE_REGISTRY=other-registry
check $n 'a delete call before anything was created' not_called '^docker rm|^kind delete'

# --- Failure after the registry exists: remove it by its id, never by its name, and leave the cluster ---

n=failed-start-removes-only-the-registry-id
run $n FAKE_START_FAILS=1
check $n 'the registry was not removed by id' called '^docker rm -f fake-registry-id$'
check $n 'a delete by name' not_called '^docker rm -f substrate-int-registry'
check $n 'the cluster was deleted before it was created' not_called '^kind delete'

# --- Failure after the cluster was requested: delete that cluster by name, and the registry by id ---

n=failed-cluster-create-deletes-what-the-run-created
run $n FAKE_CLUSTER=other-cluster
check $n 'the cluster was not deleted' called '^kind delete cluster --name substrate-int$'
check $n 'the registry was not removed by id' called '^docker rm -f fake-registry-id$'
check $n 'another cluster was deleted' not_called '^kind delete cluster --name other'
check $n 'a delete by registry name' not_called '^docker rm -f substrate-int-registry'

n=policy-run-deletes-its-own-names
run $n POLICY_RELOAD=1
check $n 'the policy cluster was not deleted' called '^kind delete cluster --name substrate-int-policy$'
check $n 'the ordinary cluster was deleted' not_called '^kind delete cluster --name substrate-int$'

# --- KEEP_CLUSTER=1 keeps what the run created, and says so ---

n=keep-deletes-nothing
run $n KEEP_CLUSTER=1
check $n 'a delete call with KEEP_CLUSTER=1' not_called '^docker rm|^kind delete'
check $n 'no message about what was kept' said 'Kept what this run created: the cluster substrate-int, the registry substrate-int-registry, /'

n=keep-early-failure-names-nothing
run $n KEEP_CLUSTER=1 FAKE_CREATE_FAILS=1
check $n 'the message names a cluster or a registry that was not created' not said 'the (cluster|registry) substrate-int'

if [ "$failures" -ne 0 ]; then
  echo "isolation test: $failures check(s) failed"
  exit 1
fi
echo "isolation test: run.sh deletes only what it created and refuses names in use"
