# shellcheck shell=bash
# Who may do what in the control plane, on kind. run.sh sources this file. It runs at the end of the ordinary run, and
# alone in make test-integration-roles, which first installs the control plane with the old list of bootstrap owners.
#
# Three agents as a consumer would add them. Each has one key: its namespace, its atespace and the prefix of its account.
# Only the operator is a bootstrap owner. Helm knows no Argo CD hook and would run the unregister Job at the install, so
# the releases leave unregister off, and the test applies the Job at the removal.

agent_release() { # <key> <helm command...>: the values of the agent, without the image of the registration Job
  local key="$1"
  shift
  "$@" -n "$key" -f "$here/roles-values.yaml" --set "actors[0].name=$key" --set "actors[0].atespace=$key" --set "actors[0].image=$counter_image"
}
registration_release() { # <key> <helm command...>
  local key="$1"
  shift
  agent_release "$key" "$@" --set "image.repository=$cluster_base/substrate-registration" --set "image.digest=$registration_digest" \
    --set "serviceAccount.name=$key-registration" --set waitSeconds=300 --set backoffLimit=0 --set job.annotations=null \
    --set "accessBindings[0].atespace=$key" --set "accessBindings[0].role=editor" --set "accessBindings[0].members[0]=user:system:serviceaccount:$key:start"
}
add_agent() {
  local key="$1"
  kubectl create namespace "$key" >/dev/null 2>&1 || true
  kubectl -n "$key" create serviceaccount start >/dev/null 2>&1 || true
  agent_release "$key" helm upgrade --install "$key-actor" charts/substrate-actor >"$logs/roles-$key-actor.log" 2>&1 || return 1
  registration_release "$key" helm upgrade --install "$key-registration" charts/substrate-registration \
    --wait --wait-for-jobs --timeout 15m >"$logs/roles-$key-registration.log" 2>&1 || return 1
}
agent_log() { kubectl -n "$1" logs -l app.kubernetes.io/part-of=substrate-registration --tail=-1; }
wait_agents() { # <pid>=<key>...
  local entry
  for entry in "$@"; do
    wait "${entry%%=*}" || { agent_log "${entry#*=}" | tail -20; fail "the registration of ${entry#*=} failed"; }
  done
}
# kubectl-ate as an account. $1 is namespace/name.
as() {
  local account="$1" file="$tmp/token-${1//\//-}"
  shift
  [ -s "$file" ] || kubectl -n "${account%%/*}" create token "${account#*/}" --audience api.ate-system.svc --duration 2h >"$file"
  kubectl-ate --preview --token-file "$file" "$@"
}
refused=0
must_refuse() { # <what> <account> <kubectl-ate arguments...>
  local what="$1" out
  shift
  if out="$(as "$@" 2>&1)"; then fail "the server allowed: $what"; fi
  [[ "$out" == *PermissionDenied* ]] || fail "$what: no PermissionDenied: $out"
  refused=$((refused + 1))
}
uid_of() { as ate-system/substrate-operator get actor "$1" -a "$1" -o json | jq -er .metadata.uid; }
operator=ate-system/substrate-operator
a=agent-a/agent-a-registration

if [ "${ROLES:-0}" = 1 ]; then
  step "Register two agents whose accounts are bootstrap owners, as before this change"
  add_agent agent-a & pid_a=$!
  add_agent agent-b & pid_b=$!
  wait_agents "$pid_a=agent-a" "$pid_b=agent-b"
  as "$a" get actor agent-b -a agent-b -o json >/dev/null || fail "an old account cannot read another agent, so the test proves nothing"
  as "$a" get atespaces >/dev/null || fail "an old account is no global owner, so the test proves nothing"
  uid_a="$(as "$a" get actor agent-a -a agent-a -o json | jq -er .metadata.uid)"
  uid_b="$(as "$a" get actor agent-b -a agent-b -o json | jq -er .metadata.uid)"
  log "the account of agent-a reads the actor of agent-b"

  step "Move to one bootstrap owner, the operator"
  old_pods="$(kubectl -n ate-system get pods -l app=ate-api-server -o name)"
  install_chart >>"$logs/helm-install.log" 2>&1 || fail "the install with one bootstrap owner did not finish"
  # An old pod answers with the old list until it ends.
  # shellcheck disable=SC2086 # one argument for each pod
  kubectl -n ate-system wait $old_pods --for=delete --timeout=300s >/dev/null || fail "an old pod of ate-api-server did not end"
  must_refuse "the old owner ate-client lists the atespaces" ate-system/ate-client get atespaces
  must_refuse "the old account of agent-a lists the atespaces" "$a" get atespaces
  must_refuse "the old account of agent-a reads agent-b" "$a" get actor agent-b -a agent-b
  for key in agent-a agent-b; do
    kubectl -n "$key" delete job -l app.kubernetes.io/part-of=substrate-registration --wait >/dev/null
    kubectl -n "$key" wait pod -l app.kubernetes.io/part-of=substrate-registration --for=delete --timeout=120s >/dev/null
  done
fi

step "Register two agents, with an operator that comes after them"
add_agent agent-a & pid_a=$!
add_agent agent-b & pid_b=$!
# The Job of an agent starts first and waits. Argo CD gives no order between the operator and the agents.
agent_waits() { [[ "$(agent_log "$1" 2>/dev/null)" == *"has a role in atespace $1"* ]]; }
wait_for 120 "the Job of agent-a waits for its role" agent_waits agent-a
install_operator agent-a=agent-a/agent-a-registration agent-b=agent-b/agent-b-registration
wait_agents "$pid_a=agent-a" "$pid_b=agent-b"
if [ "${ROLES:-0}" = 1 ]; then
  [ "$(uid_of agent-a) $(uid_of agent-b)" = "$uid_a $uid_b" ] || fail "the move recreated an actor"
  log "both actors kept their uid, and no step was manual"
fi
uid_b="$(uid_of agent-b)"
state_b() { as "$operator" get actor agent-b -a agent-b -o json | jq -S . && as "$operator" get access-policy -a agent-b -o json | jq -S .; }
state_b >"$tmp/agent-b-before.json"
api_generation() { kubectl -n ate-system get deployment ate-api-server -o jsonpath='{.metadata.generation}'; }
generation="$(api_generation)"

step "Verify that the account of agent-a has no right outside its atespace"
printf '{"metadata":{"name":"default","uid":"00000000-0000-0000-0000-000000000000","version":"1"},"bindings":[{"role":"owner","members":["user:system:serviceaccount:agent-a:agent-a-registration"]}]}' >"$tmp/grab.json"
as "$a" get actor agent-a -a agent-a >/dev/null || fail "agent-a cannot read its own actor"
template_b="$(as "$operator" get actor agent-b -a agent-b -o json | jq -er .actorTemplate.name)"
must_refuse "read an actor of agent-b" "$a" get actor agent-b -a agent-b
must_refuse "list the actors of agent-b" "$a" get actors -a agent-b
must_refuse "resume an actor of agent-b" "$a" resume actor agent-b -a agent-b
must_refuse "suspend an actor of agent-b" "$a" suspend actor agent-b -a agent-b
must_refuse "change an actor of agent-b" "$a" update actor agent-b -a agent-b --template "$template_b"
must_refuse "delete an actor of agent-b" "$a" delete actor agent-b -a agent-b
must_refuse "create an actor in the atespace of agent-b" "$a" create actor intruder -a agent-b --template "$template_b"
must_refuse "read the templates of agent-b" "$a" get actor-templates -a agent-b
must_refuse "delete the template of agent-b" "$a" delete actor-template "$template_b" -a agent-b
must_refuse "read the egress policy of agent-b" "$a" get egress-policy agent-b -a agent-b
must_refuse "delete the egress policy of agent-b" "$a" delete egress-policy agent-b -a agent-b
must_refuse "read the access policy of agent-b" "$a" get access-policy -a agent-b
must_refuse "create the access policy of agent-b" "$a" create access-policy -a agent-b -f "$tmp/grab.json"
must_refuse "change the access policy of agent-b" "$a" update access-policy -a agent-b -f "$tmp/grab.json"
must_refuse "delete the access policy of agent-b" "$a" delete access-policy -a agent-b
must_refuse "create the global access policy" "$a" create access-policy --global -f "$tmp/grab.json"
must_refuse "change the global access policy" "$a" update access-policy --global -f "$tmp/grab.json"
must_refuse "list all actors" "$a" get actors -A
must_refuse "list the atespaces" "$a" get atespaces
must_refuse "create an atespace" "$a" create atespace agent-a-more
must_refuse "delete the atespace of agent-b" "$a" delete atespace agent-b
must_refuse "an editor of agent-a changes its access policy" agent-a/start update access-policy -a agent-a -f "$tmp/grab.json"
must_refuse "an editor of agent-a reads agent-b" agent-a/start get actor agent-b -a agent-b
state_b | diff - "$tmp/agent-b-before.json" >/dev/null || fail "agent-b changed"
log "the server refused $refused calls, and agent-b is unchanged"

step "Remove agent-a with an actor that another client created at run time"
template_a="$(as "$a" get actor agent-a -a agent-a -o json | jq -er .actorTemplate.name)"
as agent-a/start create actor run-time -a agent-a --template "$template_a" >/dev/null || fail "an editor of agent-a cannot create an actor"
as agent-a/start resume actor run-time -a agent-a >/dev/null || fail "an editor of agent-a cannot resume its actor"
# The operator loses the agent first. The hook uses the role of the agent in its atespace, not the list.
install_operator agent-b=agent-b/agent-b-registration
unregister() {
  kubectl -n agent-a delete job agent-a-registration-substrate-registrat-unregister --ignore-not-found --wait >/dev/null
  registration_release agent-a helm template agent-a-registration charts/substrate-registration \
    --set unregister.enabled=true --set unregister.exclusiveAtespaces=true -s templates/configmap.yaml -s templates/unregister-job.yaml | kubectl -n agent-a apply -f - >/dev/null
  kubectl -n agent-a wait --for=condition=complete job --all --timeout=300s >/dev/null || { agent_log agent-a | tail -20; fail "the unregister hook failed"; }
}
unregister
agent_log agent-a >"$logs/roles-unregister.log"
grep -q "Delete actor agent-a/run-time" "$logs/roles-unregister.log" || fail "the hook did not delete the actor of the other client"
gone="$(as "$operator" get atespace agent-a 2>&1 || true)"
[[ "$gone" == *NotFound* ]] || fail "the atespace of agent-a is still there: $gone"
unregister
log "a repeat of the hook ends, although the account has no role any more"
state_b | diff - "$tmp/agent-b-before.json" >/dev/null || fail "the removal of agent-a changed agent-b"

step "Add an agent next to a running one"
install_operator agent-b=agent-b/agent-b-registration agent-c=agent-c/agent-c-registration
add_agent agent-c || { agent_log agent-c | tail -20; fail "the registration of agent-c failed"; }
uid_of agent-c >/dev/null || fail "agent-c has no actor"
[ "$(uid_of agent-b)" = "$uid_b" ] || fail "agent-b was recreated"
[ "$(api_generation)" = "$generation" ] || fail "an agent changed the control plane"
# The way in for a person: kubectl ate mints the token of the operator.
ATE_CLIENT_SERVICE_ACCOUNT=substrate-operator kubectl-ate get atespaces >/dev/null || fail "kubectl ate cannot act as the operator"
log "an agent was removed and one added, with no roll of the control plane"
