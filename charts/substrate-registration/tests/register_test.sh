#!/usr/bin/env bash
# Runs files/register.sh against a stub kubectl-ate that keeps its state in files.
# The stub exists because the script needs a control plane, which the checks do not have.
# It covers the swap rules and the no-change rerun. The kind harness covers the real client.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/tmp" "$work/bin" "$work/state"/{atespaces,templates,actors,policies,access,tags} "$work/actors/web"

cat >"$work/bin/kubectl-ate" <<'STUB'
#!/usr/bin/env bash
set -eu
s="$STATE"
args=()
preview=0
endpoint=""
while [ $# -gt 0 ]; do
  case "$1" in
    --preview) preview=1; shift ;;
    --endpoint) endpoint="$2"; shift 2 ;;
    --global) atespace_arg=_global; shift ;;
    --token-file | -o) shift 2 ;;
    -a) atespace_arg="$2"; shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- "${args[@]}"
# Without the endpoint the real client forwards a port to a pod, which no account of an agent may do.
[ "$endpoint" = dns:///api.ate-system.svc:443 ] || { echo "stub: the call does not go to the Service: '$endpoint'" >&2; exit 2; }
missing() { echo "rpc error: code = NotFound desc = missing" >&2; exit 1; }
aborted() { echo "rpc error: code = Aborted desc = another operation is in progress for this actor" >&2; exit 1; }
# Actors, templates and egress policies live inside an atespace, as on the server. A file of the atespace apps has the
# plain name, and a file of another atespace is named <atespace>.<name>. Every verb reads and writes inside -a.
space="${atespace_arg:-apps}"
key() { if [ "$space" = apps ]; then echo "$1"; else echo "$space.$1"; fi; }
names_in() {
  local f n
  for f in "$s/$1"/*; do
    [ -e "$f" ] || continue
    n="${f##*/}"
    case "$n" in
      *.*) [ "${n%%.*}" = "$space" ] && echo "${n#*.}" || true ;;
      *) [ "$space" = apps ] && echo "$n" || true ;;
    esac
  done
}
# An account of an agent has its role in the policy of the atespace. No atespace, no role: the answer is PermissionDenied.
if [ -n "${AGENT_ACCOUNT:-}" ]; then
  t="$space"; [ "$2" != atespace ] || t="${3:-}"
  [ -e "$s/api-down" ] || [ -e "$s/atespaces/$t" ] || { echo "rpc error: code = PermissionDenied desc = lacks a role in the atespace" >&2; exit 1; }
fi
# The Job loses its pod after this number of deletes.
if [ "$1" = delete ] && [ -e "$s/stop-after" ]; then
  n=$(cat "$s/stop-after")
  if [ "$n" = 0 ]; then echo "stub: the pod is gone" >&2; exit 1; fi
  echo $((n - 1)) >"$s/stop-after"
fi
rec() { if [ "$space" = apps ]; then echo "$*"; else echo "$* @$space"; fi >>"$s/calls"; }
verb="$1"; kind="$2"; name="${3:-}"
case "$verb $kind" in
  "get atespace")
    [ ! -e "$s/api-down" ] || { echo "rpc error: code = Unavailable desc = no ready pod" >&2; exit 1; }
    # An account with no role in the atespace. The operator grants the role after the number of reads in the file.
    if [ -e "$s/deny-atespace" ]; then
      n=$(cat "$s/deny-atespace"); echo $((n - 1)) >"$s/deny-atespace"
      if [ "$n" -gt 0 ]; then echo "rpc error: code = PermissionDenied desc = lacks can_get on atespace" >&2; exit 1; fi
      rm "$s/deny-atespace"; touch "$s/atespaces/$name"
    fi
    [ -e "$s/atespaces/$name" ] || missing; echo '{}' ;;
  "get atespaces") for f in "$s/atespaces"/*; do [ ! -e "$f" ] || jq -n --arg n "${f##*/}" '{metadata:{name:$n}}'; done | jq -s '{atespaces:.}' ;;
  "create atespace") echo "create atespace $name" >>"$s/calls"; touch "$s/atespaces/$name" ;;
  "get actor-template") [ -e "$s/templates/$(key "$name")" ] || missing
    # The status of the golden snapshot: built (the default), still building, or failed for good.
    if [ -e "$s/golden-failed" ]; then echo '{"status":{"goldenSnapshotStatus":{"errorMessage":"WarmupFailed: probe timed out"}}}'
    elif [ -e "$s/golden-pending" ]; then echo '{}'
    else echo '{"status":{"goldenSnapshotStatus":{"goldenTag":{"atespace":"apps","name":"golden"}}}}'; fi ;;
  "get actor-templates")
    [ ! -e "$s/fail-list-templates" ] || { echo "rpc error: code = Unavailable desc = control plane busy" >&2; exit 1; }
    [ ! -e "$s/malformed-template-list" ] || { echo '{"actorTemplates":[{"metadata":'; exit 0; }
    [ ! -e "$s/empty-template-list" ] || exit 0
    # The Job writes the list under its work directory. A directory in the way makes the write fail.
    # The newest temporary directory of the default place is the work directory of the Job that calls.
    if [ -e "$s/block-write" ]; then d="$(ls -dt "$(dirname "$(mktemp -u)")"/tmp.* | head -1)"; mkdir -p "$d/templates.json"; fi
    # The uid of a template is "uid-" and its name. The server names the golden actor of a template after the uid.
    # A long list: the file "big-template-list" holds the number of extra templates. The size goes to "list-bytes".
    {
      names_in templates
      if [ -e "$s/big-template-list" ]; then for i in $(seq 1 "$(cat "$s/big-template-list")"); do echo "padding-$i-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"; done; fi
    } | { if [ -e "$s/no-template-uid" ]; then jq -R '{metadata:{name:.}}'; else jq -R '{metadata:{name:., uid:("uid-" + .)}}'; fi; } | jq -s '{actorTemplates:.}' >"$s/list.out"
    wc -c <"$s/list.out" | tr -d ' ' >"$s/list-bytes"; cat "$s/list.out" ;;
  "create actor-template")
    # The server forbids a snapshot location unless the client sends the preview flag.
    [ "$preview" = 1 ] || { echo "rpc error: code = InvalidArgument desc = actor_template.snapshot_config.storage_location: Forbidden" >&2; exit 1; }
    n="$(sed -n 's/^  name: //p' "$4")"
    space="$(sed -n 's/^  atespace: //p' "$4")"; space="${space:-apps}"
    rec "create actor-template $n"; touch "$s/templates/$(key "$n")" ;;
  "delete actor-template")
    # The server answers Aborted once while it is busy with the template.
    if [ -e "$s/abort-delete" ]; then rm "$s/abort-delete"; echo "rpc error: code = Aborted desc = another operation is in progress" >&2; exit 1; fi
    rec "delete actor-template $name"; rm -f "$s/templates/$(key "$name")" ;;
  "get actors")
    [ ! -e "$s/fail-list-actors" ] || { echo "rpc error: code = Unavailable desc = control plane busy" >&2; exit 1; }
    [ ! -e "$s/malformed-actor-list" ] || { echo '{"actors":[{"metadata":'; exit 0; }
    [ ! -e "$s/null-actor-list" ] || { echo null; exit 0; }
    for n in $(names_in actors); do
      read -r t _ <"$s/actors/$(key "$n")" || true
      jq -n --arg n "$n" --arg t "${t:-}" '{metadata:{name:$n},actorTemplate:{name:$t}}'
    done | jq -s '{actors:.}' ;;
  "get actor") [ -e "$s/actors/$(key "$name")" ] || missing
    [ ! -e "$s/fail-get-actor" ] || { echo "rpc error: code = Unavailable desc = control plane busy" >&2; exit 1; }
    read -r t st <"$s/actors/$(key "$name")"
    # A delete that finishes after a few reads: the actor is gone on the read that counts down to 0.
    if [ "$st" = ACTOR_STATE_DELETING ] && [ -e "$s/deleting-gone-after" ]; then
      n=$(cat "$s/deleting-gone-after")
      if [ "$n" -le 1 ]; then rm -f "$s/deleting-gone-after" "$s/actors/$(key "$name")"; missing; fi
      echo $((n - 1)) >"$s/deleting-gone-after"
    fi
    jq -n --arg t "$t" --arg st "$st" '{actorTemplate:{name:$t},status:{state:$st}}' ;;
  "create actor")
    rec "create actor $name $5"; echo "$5 ACTOR_STATE_SUSPENDED" >"$s/actors/$(key "$name")" ;;
  "update actor")
    rec "update actor $name $5"
    [ -e "$s/actors/$(key "$name")" ] || missing
    [ ! -e "$s/abort-update" ] || aborted
    if [ -e "$s/abort-update-once" ]; then rm "$s/abort-update-once"; aborted; fi
    # The actor starts to run between the read of the Job and its update: the server refuses, and the actor runs.
    if [ -e "$s/refuse-update-and-run" ]; then read -r t _ <"$s/actors/$(key "$name")"; echo "$t ACTOR_STATE_RUNNING" >"$s/actors/$(key "$name")"; echo "rpc error: code = FailedPrecondition desc = actor is not suspended" >&2; exit 1; fi
    if [ -e "$s/refuse-update" ]; then echo "rpc error: code = FailedPrecondition desc = snapshot location differs" >&2; exit 1; fi
    if [ -e "$s/fail-update" ]; then echo "rpc error: code = Unavailable desc = control plane busy" >&2; exit 1; fi
    read -r _ st <"$s/actors/$(key "$name")"; echo "$5 $st" >"$s/actors/$(key "$name")" ;;
  "revert actor")
    rec "revert actor $name"
    [ -e "$s/actors/$(key "$name")" ] || missing
    [ ! -e "$s/abort-revert" ] || aborted
    if [ -e "$s/abort-revert-once" ]; then rm "$s/abort-revert-once"; aborted; fi
    # Another client reverts the actor first: the server refuses, and the actor is suspended.
    if [ -e "$s/refuse-revert-and-suspend" ]; then read -r t _ <"$s/actors/$(key "$name")"; echo "$t ACTOR_STATE_SUSPENDED" >"$s/actors/$(key "$name")"; echo "rpc error: code = FailedPrecondition desc = actor is not crashed" >&2; exit 1; fi
    if [ -e "$s/refuse-revert" ]; then echo "rpc error: code = FailedPrecondition desc = revert refused" >&2; exit 1; fi
    if [ -e "$s/fail-revert" ]; then echo "rpc error: code = Unavailable desc = control plane busy" >&2; exit 1; fi
    read -r t st <"$s/actors/$(key "$name")"
    # The revert is idempotent: a call on a reverting actor finishes it. A first call can stop at REVERTING.
    if [ -e "$s/revert-async" ] && [ "$st" != ACTOR_STATE_REVERTING ]; then echo "$t ACTOR_STATE_REVERTING" >"$s/actors/$(key "$name")"
    else echo "$t ACTOR_STATE_SUSPENDED" >"$s/actors/$(key "$name")"; fi ;;
  "resume actor")
    rec "resume actor $name"
    [ -e "$s/actors/$(key "$name")" ] || missing
    read -r t _ <"$s/actors/$(key "$name")"; echo "$t ACTOR_STATE_RUNNING" >"$s/actors/$(key "$name")" ;;
  "delete actor") [ ! -e "$s/fail-delete" ] || { echo "rpc error: code = Unavailable desc = control plane busy" >&2; exit 1; }
    [ -e "$s/actors/$(key "$name")" ] || missing
    rec "delete actor $name"; rm -f "$s/actors/$(key "$name")" "$s/policies/$(key "$name")"
    [ ! -e "$s/respawn" ] || touch "$s/actors/$(key "$name")" ;;
  "get tags") names_in tags | jq -R '{metadata:{name:.}}' | jq -s '{tags:.}' ;;
  "delete tag") rec "delete tag $name"; rm -f "$s/tags/$(key "$name")" ;;
  "delete atespace") [ -e "$s/atespaces/$name" ] || missing
    # An atespace with an actor or a template of its own is not empty. The server answers FailedPrecondition.
    space="$name"
    if [ -n "$(names_in actors)$(names_in templates)$(names_in tags)" ]; then echo "rpc error: code = FailedPrecondition desc = atespace is not empty" >&2; exit 1; fi
    echo "delete atespace $name" >>"$s/calls"; rm -f "$s/atespaces/$name" "$s/access/$name" ;;
  "get egress-policy")
    [ ! -e "$s/fail-policy-read" ] || { echo "rpc error: code = Unavailable desc = control plane busy" >&2; exit 1; }
    # A missing policy is an empty result with exit code 0, or NotFound with exit code 1. The client may do either.
    if [ ! -e "$s/policies/$(key "$name")" ]; then [ ! -e "$s/policy-notfound" ] || missing; exit 0; fi
    jq '{metadata:{uid:"u1",version:"3"},rules:.rules}' "$s/policies/$(key "$name")" ;;
  "create egress-policy") rec "create egress-policy $name"; cp "$5" "$s/policies/$(key "$name")" ;;
  "update egress-policy")
    jq -e '.metadata.uid == "u1" and .metadata.version == "3"' "$5" >/dev/null
    rec "update egress-policy $name"; cp "$5" "$s/policies/$(key "$name")" ;;
  "delete egress-policy") rec "delete egress-policy $name"; rm -f "$s/policies/$(key "$name")" ;;
  "get access-policy")
    [ ! -e "$s/fail-policy-get" ] || { echo "rpc error: code = Unavailable desc = control plane busy" >&2; exit 1; }
    # A missing policy is an empty result with exit code 0, as the real client answers.
    if [ -e "$s/access/$atespace_arg" ]; then cat "$s/access/$atespace_arg"; else echo "atespace \"$atespace_arg\" has no access policy" >&2; fi ;;
  "create access-policy")
    echo "create access-policy $atespace_arg" >>"$s/calls"
    # Another client writes the policy first: ours is refused, and the other write stays.
    if [ -e "$s/race-create" ]; then
      echo '{"bindings":[{"role":"editor","members":["user:system:serviceaccount:a:other"]}],"metadata":{"uid":"p1","version":"1"}}' >"$s/access/$atespace_arg"
      rm "$s/race-create"
      echo "rpc error: code = AlreadyExists desc = AccessPolicy already exists" >&2; exit 1
    fi
    jq '. + {metadata: {uid: "p1", version: "1"}}' "$4" >"$s/access/$atespace_arg" ;;
  "update access-policy")
    jq -e '.metadata.uid == "p1" and .metadata.version == "1"' "$4" >/dev/null
    echo "update access-policy $atespace_arg" >>"$s/calls"
    # The policy changed after the read: the server answers Aborted once, and the other write is stored.
    if [ -e "$s/race-update" ]; then
      echo '{"bindings":[{"role":"editor","members":["user:system:serviceaccount:a:other"]}],"metadata":{"uid":"p1","version":"1"}}' >"$s/access/$atespace_arg"
      rm "$s/race-update"
      echo "rpc error: code = Aborted desc = AccessPolicy version conflict" >&2; exit 1
    fi
    cp "$4" "$s/access/$atespace_arg" ;;
  *) echo "stub: unexpected $*" >&2; exit 2 ;;
esac
STUB
chmod +x "$work/bin/"*

run() {
  : >"$work/state/calls"
  PATH="$work/bin:$PATH" STATE="$work/state" ACTORS_DIR="$work/actors" PLAN="${plan_file:-$work/plan}" BINDINGS="$work/bindings" TMPDIR="$work/tmp" \
    POLL_SECONDS=0 OPERATOR="${operator:-false}" WAIT_SECONDS="${wait_seconds:-1}" ACTOR_DATA_WAIT_SECONDS=1 bash "$here/../files/register.sh" >"$work/out" 2>&1
}

run_unregister() {
  : >"$work/state/calls"
  PATH="$work/bin:$PATH" STATE="$work/state" ACTORS_DIR="$work/actors" PLAN="${plan_file:-$work/plan}" BINDINGS="$work/bindings" TMPDIR="$work/tmp" POLL_SECONDS=0 WAIT_SECONDS=1 AGENT_ACCOUNT=1 bash "$here/../files/register.sh" unregister >"$work/out" 2>&1
}

pass() { run || { cat "$work/out"; echo "FAIL: $1 (the script failed)" >&2; exit 1; }; }

expect_calls() {
  if ! diff <(printf '%s' "$1") "$work/state/calls" >/dev/null; then
    echo "FAIL: $2. Expected calls:" >&2
    printf '%s' "$1" >&2
    echo "Got:" >&2
    cat "$work/state/calls" >&2
    exit 1
  fi
  echo "ok: $2"
}

# Assertions on the log. Each one fails the suite itself: a bare "! grep" and a "grep && grep" do not stop "set -e".
must_match() { grep -q -- "$1" "$work/out" || { echo "FAIL: $2 (the log lacks: $1)" >&2; cat "$work/out" >&2; exit 1; }; }
must_not_match() { if grep -q -- "$1" "$work/out"; then echo "FAIL: $2 (the log has: $1)" >&2; cat "$work/out" >&2; exit 1; fi; }

# A run that must fail and leave the actor, its template and its egress policy as they were.
# $1 is the expected message, $2 the name of the check, $3 the actor file before the run.
expect_refusal() {
  local before
  before="$(cat "$work/state/actors/web")"
  if run; then echo "FAIL: $2 (the Job succeeded)" >&2; cat "$work/out" >&2; exit 1; fi
  grep -q -- "$1" "$work/out" || { echo "FAIL: $2 (no actionable message: $1)" >&2; cat "$work/out" >&2; exit 1; }
  [ "$(cat "$work/state/actors/web")" = "$before" ] || { echo "FAIL: $2 (the actor changed)" >&2; exit 1; }
  if grep -q '^delete actor \|^create actor ' "$work/state/calls"; then echo "FAIL: $2 (the actor was deleted or created)" >&2; cat "$work/state/calls" >&2; exit 1; fi
}

# Sets what the ConfigMap holds: a template version and the host in the egress rule.
configure() {
  local template="$1" host="$2"
  printf 'web apps web-%s egress-%s\n' "$template" "$host" >"$work/plan"
  printf 'web-%s' "$template" >"$work/actors/web/template-name"
  printf 'egress-%s' "$host" >"$work/actors/web/egress-hash"
  printf 'metadata:\n  atespace: apps\n  name: web-%s\n' "$template" >"$work/actors/web/template.yaml"
  printf '{"metadata":{"atespace":"apps","name":"default"},"rules":[{"https":{"hostnames":["%s"]}}]}' "$host" >"$work/actors/web/egress-policy.json"
}

t1=aaaaaaaaaa
t2=bbbbbbbbbb

configure "$t1" one
pass "new actor"
expect_calls "create atespace apps
create actor-template web-$t1
create actor web web-$t1
create egress-policy web
" "a new actor gets its atespace, template, actor and egress policy"

pass "rerun"
expect_calls "" "a rerun on unchanged input changes nothing"

configure "$t1" two
pass "egress change"
expect_calls "update egress-policy web
" "an egress-only change updates the policy in place and leaves the actor alone"

configure "$t2" two
echo "web-$t1 ACTOR_STATE_RUNNING" >"$work/state/actors/web"
if run; then echo "FAIL: a busy actor did not fail the Job" >&2; exit 1; fi
grep -q "FAILED: busy actors" "$work/out"
expect_calls "" "a busy actor is left alone and fails the Job with a message"

echo "web-$t1 ACTOR_STATE_SUSPENDED" >"$work/state/actors/web"
pass "suspended swap"
expect_calls "create actor-template web-$t2
update actor web web-$t2
delete actor-template web-$t1
" "a suspended actor moves to the new template in place and keeps its state"

pass "rerun after swap"
expect_calls "" "a rerun after the swap changes nothing"

# The new template does not start, for example because its image cannot be pulled. The actor keeps its old template.
configure "$t1" two
touch "$work/state/golden-failed"
expect_refusal "the new template web-$t1 does not start: WarmupFailed" "new template fails"
expect_calls "create actor-template web-$t1
" "a suspended actor does not move to a template that does not start"
[ -e "$work/state/templates/web-$t2" ] || { echo "FAIL: the template of the actor was deleted" >&2; exit 1; }
must_match "keeps working on web-$t2" "the message says that the actor still works"
expect_refusal "does not start" "new template fails, second run"
expect_calls "delete actor-template web-$t1
create actor-template web-$t1
" "a later run makes the failed template again, because the server does not build it again"
configure "$t2" two
pass "back to the old values"
expect_calls "delete actor-template web-$t1
" "the old values need no move, and the failed template goes"
rm "$work/state/golden-failed"
configure "$t1" two
touch "$work/state/golden-pending"
expect_refusal "did not build its golden snapshot in time" "new template, build too slow"
expect_calls "create actor-template web-$t1
" "a suspended actor does not move before the new template is proven"
rm "$work/state/golden-pending" "$work/state/templates/web-$t1"

# The server refuses the in-place update: the actor, its template and its state stay, and the Job fails.
configure "$t1" two
touch "$work/state/refuse-update"
expect_refusal "refused the in-place update" "refused update"
grep -q "FAILED: the sync left these actors as they are" "$work/out"
expect_calls "create actor-template web-$t1
update actor web web-$t1
" "a refused in-place update deletes and recreates nothing"
[ -e "$work/state/templates/web-$t2" ] || { echo "FAIL: the template of the actor was deleted" >&2; exit 1; }
grep -q "kubectl ate get actor web -a apps" "$work/out"
must_not_match "kubectl ate delete" "a refusal must not advise a delete"
echo "ok: the refusal names a read-only command and gives no delete command"
expect_refusal "refused the in-place update" "refused update, second run"
expect_calls "update actor web web-$t1
" "a retry after a refused update repeats only the update"
rm "$work/state/refuse-update"

# Any other error on the update fails the Job and keeps the actor.
touch "$work/state/fail-update"
expect_refusal "control plane busy" "failed update"
expect_calls "update actor web web-$t1
" "an update that fails for another reason deletes and recreates nothing"
rm "$work/state/fail-update"
pass "update after refusal"
expect_calls "update actor web web-$t1
delete actor-template web-$t2
" "after the refusal ends, the update moves the actor and only then the old template goes"

configure "$t2" two
echo "web-$t1 ACTOR_STATE_CRASHED" >"$work/state/actors/web"
pass "crashed swap"
expect_calls "revert actor web
create actor-template web-$t2
update actor web web-$t2
delete actor-template web-$t1
" "a crashed actor with an old template is reverted, and then moves in place"

echo "web-$t2 ACTOR_STATE_CRASHED" >"$work/state/actors/web"
pass "crashed, template current"
expect_calls "revert actor web
" "a crashed actor with the current template is reverted and keeps its identity"

# The server refuses the revert: the crashed actor stays as it is, and the Job fails.
configure "$t2" two
touch "$work/state/refuse-revert"
echo "web-$t2 ACTOR_STATE_CRASHED" >"$work/state/actors/web"
expect_refusal "refused to revert" "crashed, revert refused"
expect_calls "revert actor web
" "a crashed actor that cannot be reverted is left alone"
grep -q "kubectl ate get actor web -a apps" "$work/out"
must_not_match "kubectl ate delete" "a refusal must not advise a delete"
echo "ok: the refusal names a read-only command and gives no delete command"
expect_refusal "refused to revert" "crashed, revert refused, second run"
expect_calls "revert actor web
" "a retry repeats only the revert"

configure "$t1" two
echo "web-$t2 ACTOR_STATE_CRASHED" >"$work/state/actors/web"
touch "$work/state/templates/web-$t2"
expect_refusal "refused to revert" "crashed, revert refused, old template"
expect_calls "revert actor web
" "a crashed actor with an old template that cannot be reverted keeps its template"
[ -e "$work/state/templates/web-$t2" ] || { echo "FAIL: the template of the crashed actor was deleted" >&2; exit 1; }
rm "$work/state/refuse-revert"

touch "$work/state/fail-revert"
echo "web-$t1 ACTOR_STATE_CRASHED" >"$work/state/actors/web"
if run; then echo "FAIL: a revert error other than FailedPrecondition did not fail the Job" >&2; exit 1; fi
expect_calls "revert actor web
" "a revert that fails for another reason fails the Job and deletes nothing"
rm "$work/state/fail-revert"

# An actor in deleting is not deleted again. The Job waits, with a limit, until the delete is done.
configure "$t2" two
rm -f "$work/state/templates"/* "$work/state/policies"/* && touch "$work/state/templates/web-$t2"
echo "web-$t2 ACTOR_STATE_DELETING" >"$work/state/actors/web"
expect_refusal "still deleting" "deleting, stuck"
expect_calls "" "an actor that stays in deleting fails the Job and receives no delete"
echo 3 >"$work/state/deleting-gone-after"
pass "deleting, finishes"
expect_calls "create actor web web-$t2
create egress-policy web
" "an actor that finishes deleting is created again, and the Job sent no delete"
pass "deleting, rerun"
expect_calls "" "a rerun after the delete changes nothing"

# A state that the script does not know: the Job leaves the actor and fails with the state.
configure "$t1" two
echo "web-$t2 ACTOR_STATE_UNSPECIFIED" >"$work/state/actors/web"
expect_refusal "state is unknown" "unknown state"
expect_calls "" "an actor in an unknown state with another template is left alone"
echo "web-$t2 " >"$work/state/actors/web"
expect_refusal "state is unknown" "empty state"
expect_calls "" "an actor with no state with another template is left alone"

# A state that this release does not know is held, with the current template and with an old one.
configure "$t2" three
echo "web-$t2 ACTOR_STATE_FROM_A_NEWER_SERVER" >"$work/state/actors/web"
touch "$work/state/templates/web-$t1"
expect_refusal "state is unknown" "new state, current template"
expect_calls "" "an actor in a state that the Job does not know is held with the current template"
configure "$t1" two
expect_refusal "state is unknown" "new state, old template"
expect_calls "" "an actor in a state that the Job does not know is held with an old template"
rm -f "$work/state/templates/web-$t1"

# An actor with no known state is held before the Job looks at the drift: no egress update, no cleanup.
configure "$t2" three
echo "web-$t2 ACTOR_STATE_UNSPECIFIED" >"$work/state/actors/web"
touch "$work/state/templates/web-$t1"
expect_refusal "state is unknown" "unknown state, current template"
expect_calls "" "an actor in an unknown state with the current template gets no egress update and no cleanup"
echo "web-$t2 " >"$work/state/actors/web"
expect_refusal "state is unknown" "empty state, current template"
expect_calls "" "an actor with no state with the current template gets no egress update and no cleanup"
rm -f "$work/state/templates/web-$t1"

# The actor starts to run between the read and the update. The server refuses, and the Job re-reads: the actor is busy.
configure "$t1" two
echo "web-$t2 ACTOR_STATE_SUSPENDED" >"$work/state/actors/web"
touch "$work/state/refuse-update-and-run"
if run; then echo "FAIL: a busy actor after a refused update did not fail the Job" >&2; exit 1; fi
grep -q "FAILED: busy actors" "$work/out"
must_not_match "kubectl ate delete" "a refusal must not advise a delete"
expect_calls "create actor-template web-$t1
update actor web web-$t1
" "an update that is refused because the actor started is reported as busy, not as a refusal to discard"
[ "$(awk '{print $1, $2}' "$work/state/actors/web")" = "web-$t2 ACTOR_STATE_RUNNING" ] || { echo "FAIL: the busy actor changed" >&2; exit 1; }
rm "$work/state/refuse-update-and-run"

# Another client reverts the actor first. The server refuses, and the Job re-reads: the actor is suspended.
rm -f "$work/state/templates"/*; touch "$work/state/templates/web-$t2"
configure "$t2" two
echo "web-$t2 ACTOR_STATE_CRASHED" >"$work/state/actors/web"
touch "$work/state/refuse-revert-and-suspend"
pass "revert race, current template"
expect_calls "revert actor web
" "a revert that another client did first needs nothing more when the template is current"
configure "$t1" two
echo "web-$t2 ACTOR_STATE_CRASHED" >"$work/state/actors/web"
rm -f "$work/state/templates"/*; touch "$work/state/templates/web-$t2"
pass "revert race, old template"
expect_calls "revert actor web
create actor-template web-$t1
update actor web web-$t1
delete actor-template web-$t2
" "a revert that another client did first lets the Job move the actor to the new template"
rm "$work/state/refuse-revert-and-suspend"

# An earlier revert request stopped at REVERTING. Waiting never finishes it: the Job calls the idempotent revert again.
configure "$t2" two
rm -f "$work/state/templates"/*; touch "$work/state/templates/web-$t2"
echo "web-$t2 ACTOR_STATE_REVERTING" >"$work/state/actors/web"
pass "reverting, current template"
expect_calls "revert actor web
" "an actor left in reverting is reverted again, and nothing else happens when its template is current"
configure "$t1" two
rm -f "$work/state/templates"/*; touch "$work/state/templates/web-$t2"
echo "web-$t2 ACTOR_STATE_REVERTING" >"$work/state/actors/web"
pass "reverting, old template"
expect_calls "revert actor web
create actor-template web-$t1
update actor web web-$t1
delete actor-template web-$t2
" "an actor left in reverting is reverted again and then moved to the new template"
touch "$work/state/refuse-revert"
echo "web-$t1 ACTOR_STATE_REVERTING" >"$work/state/actors/web"
expect_refusal "still reverting" "reverting, refused"
expect_calls "revert actor web
" "a revert that the server refuses on a reverting actor holds it, with no other call"
rm "$work/state/refuse-revert"
# A first revert call can stop at REVERTING. The second call finishes it.
touch "$work/state/revert-async"
configure "$t1" two
rm -f "$work/state/templates"/*; touch "$work/state/templates/web-$t1"
echo "web-$t1 ACTOR_STATE_CRASHED" >"$work/state/actors/web"
pass "async revert, current template"
expect_calls "revert actor web
revert actor web
" "a crashed actor whose revert stops at reverting is reverted again"
rm "$work/state/revert-async"

# The server answers Aborted when another operation holds the lease of the actor. The Job reads again and tries
# again, within a limit. It deletes nothing.
touch "$work/state/abort-revert-once"
echo "web-$t1 ACTOR_STATE_CRASHED" >"$work/state/actors/web"
pass "revert aborted once"
expect_calls "revert actor web
revert actor web
" "a revert that the server aborts once is tried again"
touch "$work/state/abort-revert"
echo "web-$t1 ACTOR_STATE_CRASHED" >"$work/state/actors/web"
expect_refusal "stayed busy" "revert aborted for good"
expect_calls "revert actor web
revert actor web
revert actor web
revert actor web
revert actor web
" "a revert that the server keeps aborting is tried 5 times and then held"
rm "$work/state/abort-revert"
configure "$t2" two
echo "web-$t1 ACTOR_STATE_SUSPENDED" >"$work/state/actors/web"
touch "$work/state/abort-update-once"
pass "update aborted once"
expect_calls "create actor-template web-$t2
update actor web web-$t2
update actor web web-$t2
delete actor-template web-$t1
" "an update that the server aborts once is tried again"
configure "$t1" two
echo "web-$t2 ACTOR_STATE_SUSPENDED" >"$work/state/actors/web"
touch "$work/state/abort-update"
expect_refusal "stayed busy" "update aborted for good"
expect_calls "create actor-template web-$t1
update actor web web-$t1
update actor web web-$t1
update actor web web-$t1
update actor web web-$t1
update actor web web-$t1
" "an update that the server keeps aborting is tried 5 times and then held"
rm "$work/state/abort-update"
rm -f "$work/state/templates/web-$t1"

# Another client's actor uses an older template that matches the pattern of this actor: it stays.
configure "$t2" two
echo "web-$t2 ACTOR_STATE_SUSPENDED" >"$work/state/actors/web"
echo "web-$t1 ACTOR_STATE_RUNNING" >"$work/state/actors/session-1"
touch "$work/state/templates/web-$t1"
pass "older template in use"
expect_calls "" "an older template that another actor uses is not deleted by a normal sync"
grep -q "Keep old template apps/web-$t1" "$work/out"
rm "$work/state/actors/session-1"
pass "older template free"
expect_calls "delete actor-template web-$t1
" "an older template that no actor uses is deleted"

configure "$t1" two
rm "$work/actors/web/template-name"
status=0
run || status=$?
[ "$status" = 3 ] || { echo "FAIL: a ConfigMap that is not current gave exit code $status, not 3, which ends the Job" >&2; exit 1; }
expect_calls "" "a ConfigMap that is not current changes nothing"
echo "ok: the script refuses a ConfigMap that does not hold the planned template"

# A warm actor is resumed when it is suspended, and left alone when it runs.
configure "$t1" two
printf 'web apps web-%s egress-%s warm
' "$t1" two >"$work/plan"
rm -f "$work/state/actors/web" "$work/state/policies/web" "$work/state/templates"/*
pass "warm, new"
expect_calls "create actor-template web-$t1
create actor web web-$t1
create egress-policy web
resume actor web
" "a new warm actor is resumed after it is created"
pass "warm, running"
expect_calls "" "a warm actor that runs is left alone"
echo "web-$t1 ACTOR_STATE_SUSPENDED" >"$work/state/actors/web"
pass "warm, suspended"
expect_calls "resume actor web
" "a warm actor that was suspended is resumed"
printf 'web apps web-%s egress-%s cold
' "$t1" two >"$work/plan"
echo "web-$t1 ACTOR_STATE_SUSPENDED" >"$work/state/actors/web"
pass "cold, suspended"
expect_calls "" "a cold actor that is suspended stays suspended"

long=$(printf 'a%.0s' {1..60})
mkdir -p "$work/actors/$long"
printf '%s apps %s-cccccccccc egress-x\n' "$long" "${long:0:52}" >"$work/plan"
printf '%s-cccccccccc' "${long:0:52}" >"$work/actors/$long/template-name"
printf 'egress-x' >"$work/actors/$long/egress-hash"
printf 'metadata:\n  name: %s-cccccccccc\n' "${long:0:52}" >"$work/actors/$long/template.yaml"
rm -f "$work/state/actors/web" "$work/state/policies/web" "$work/state/templates"/*
touch "$work/state/templates/${long:0:52}-dddddddddd"
pass "long name"
expect_calls "create actor-template ${long:0:52}-cccccccccc
create actor $long ${long:0:52}-cccccccccc
delete actor-template ${long:0:52}-dddddddddd
" "an old template of an actor with a long name is deleted"

# A delete that the server answers with Aborted is tried again.
rm -f "$work/state/actors/$long" "$work/state/policies/$long" "$work/state/templates"/*
touch "$work/state/templates/${long:0:52}-eeeeeeeeee"
touch "$work/state/abort-delete"
pass "retry after Aborted"
expect_calls "create actor-template ${long:0:52}-cccccccccc
create actor $long ${long:0:52}-cccccccccc
delete actor-template ${long:0:52}-eeeeeeeeee
" "a delete that the server answers with Aborted is tried again"

# A template-only entry: its template and the golden snapshot, and no actor and no egress policy.
template_only() {
  configure "$1" two
  printf 'web apps web-%s egress-two template
' "$1" >"$work/plan"
  rm -f "$work/actors/web/egress-policy.json"
}
rm -rf "$work/state"/{actors,templates,policies}/*
touch "$work/state/atespaces/apps"
template_only "$t1"
pass "template only, new"
expect_calls "create actor-template web-$t1
" "a template-only entry creates its template, and no actor and no egress policy"
pass "template only, rerun"
expect_calls "" "a rerun of a template-only entry changes nothing"

template_only "$t2"
touch "$work/state/golden-pending"
if run; then echo "FAIL: the Job did not wait for the golden snapshot" >&2; exit 1; fi
grep -q "Timed out after 1 seconds: golden snapshot of template apps/web-$t2" "$work/out"
expect_calls "create actor-template web-$t2
" "a new template waits for its golden snapshot and keeps the older template"
rm "$work/state/golden-pending"

# Another client created an actor from the older template, so that template stays.
echo "web-$t1 ACTOR_STATE_RUNNING" >"$work/state/actors/session-1"
pass "template only, older template in use"
expect_calls "" "an older template that an actor uses stays"
grep -q "Keep old template apps/web-$t1" "$work/out"
rm "$work/state/actors/session-1"
pass "template only, older template free"
expect_calls "delete actor-template web-$t1
" "an older template that no actor uses is deleted"

template_only "$t1"
touch "$work/state/golden-failed"
if run; then echo "FAIL: a failed golden snapshot did not fail the Job" >&2; exit 1; fi
grep -q "FAILED: the golden snapshot of apps/web-$t1 failed: WarmupFailed" "$work/out"
expect_calls "create actor-template web-$t1
" "a failed golden snapshot fails the Job with its error"
if run; then echo "FAIL: a golden snapshot that failed again did not fail the Job" >&2; exit 1; fi
expect_calls "delete actor-template web-$t1
create actor-template web-$t1
" "a later run makes the failed template of a template-only entry again"
echo "web-$t1 ACTOR_STATE_SUSPENDED" >"$work/state/actors/session-1"
if run; then echo "FAIL: a failed golden snapshot in use did not fail the Job" >&2; exit 1; fi
expect_calls "" "a failed template that an actor uses stays"
rm "$work/state/golden-failed"
rm -rf "$work/state"/{actors,templates,policies}/*

# With no golden snapshot the server never reports one, so the Job must not wait.
template_only "$t1"
sed -i.bak 's/ template$/ template-no-golden/' "$work/plan"
touch "$work/state/golden-pending"
pass "template only, no golden snapshot"
expect_calls "create actor-template web-$t1
" "a template-only entry without a golden snapshot does not wait"
rm "$work/state/golden-pending"
rm -rf "$work/state"/{actors,templates,policies}/*

# Access bindings: the Job grants a role to a member and changes nothing when the member has it.
: >"$work/plan"
member=user:system:serviceaccount:pr-agent:substrate-idle-suspend
printf 'ops editor %s
' "$member" >"$work/bindings"
pass "binding, no policy"
expect_calls "create atespace ops
create access-policy ops
" "a binding in an atespace with no policy creates the atespace and the policy"
pass "binding rerun"
expect_calls "" "a rerun of a binding that holds changes nothing"

printf 'ops editor %s
ops editor user:system:serviceaccount:pr-agent:other
' "$member" >"$work/bindings"
pass "binding, second member"
expect_calls "update access-policy ops
" "a second member of the same role is added to the binding, and the first stays"
check_policy() { jq -e "$1" "$work/state/access/ops" >/dev/null || { echo "FAIL: $2" >&2; cat "$work/state/access/ops" >&2; exit 1; }; echo "ok: $2"; }
check_policy '.bindings | length == 1 and (.[0].members | length == 2)' "the two members share one binding"

printf 'ops viewer %s
' "$member" >>"$work/bindings"
pass "binding, second role"
expect_calls "update access-policy ops
" "a member of a new role adds a binding and removes nobody"
check_policy '.bindings | length == 2 and (.[0].members | length == 2)' "the first binding is unchanged"
pass "binding, rerun after update"
expect_calls "" "a rerun after the updates changes nothing"

touch "$work/state/fail-policy-get"
if run; then echo "FAIL: a failed read of the access policy did not fail the Job" >&2; exit 1; fi
expect_calls "" "a failed read of the access policy fails the Job and writes nothing"
rm "$work/state/fail-policy-get"

# A create that loses a race: the member is added to the policy that the other client wrote.
check_access() { jq -e "$2" "$work/state/access/$1" >/dev/null || { echo "FAIL: $3" >&2; cat "$work/state/access/$1" >&2; exit 1; }; echo "ok: $3"; }
printf 'race editor %s\n' "$member" >"$work/bindings"
touch "$work/state/race-create"
pass "binding, lost create"
expect_calls "create atespace race
create access-policy race
update access-policy race
" "a create that finds a policy written first adds the member to it"
check_access race '(.bindings[0].members | length) == 2 and (.bindings[0].members | index("user:system:serviceaccount:a:other") != null)' "the write of the other client stays"

# An update that loses a race: the Job reads again, and the other write and the grant are both there.
printf 'race editor user:system:serviceaccount:pr-agent:third\n' >"$work/bindings"
touch "$work/state/race-update"
pass "binding, aborted update"
expect_calls "update access-policy race
update access-policy race
" "an update that the server aborts is read again and applied to the newer policy"
check_access race '(.bindings[0].members | sort) == ["user:system:serviceaccount:a:other", "user:system:serviceaccount:pr-agent:third"]' "the write of the other client and the grant are both there"

# A live policy with no bindings key, and a binding with no members list.
printf '{"metadata":{"uid":"p1","version":"1"}}\n' >"$work/state/access/bare"
touch "$work/state/atespaces/bare"
printf 'bare editor %s\n' "$member" >"$work/bindings"
pass "binding, policy without bindings"
expect_calls "update access-policy bare
" "a policy with no bindings key gets its first binding"
printf '{"bindings":[{"role":"editor"}],"metadata":{"uid":"p1","version":"1"}}\n' >"$work/state/access/bare"
pass "binding, role without members"
expect_calls "update access-policy bare
" "a binding with no members list takes the member"
check_access bare '.bindings[0].members == ["user:system:serviceaccount:pr-agent:substrate-idle-suspend"]' "the member is the only one of the binding"

# "grep -q" ends at the first match. In a pipe the writer can then die of SIGPIPE, and pipefail reads the match as none.
if grep -nE '\| *(grep -[a-zA-Z]*q|head)' "$here/../files/register.sh"; then echo "FAIL: a pipe into a reader that ends early" >&2; exit 1; fi
echo "ok: no pipe ends in a reader that ends early"

# Unregister: the actor, then its templates. NotFound is success. The atespace stays, and with it the role of the account.
configure "$t1" two
rm -rf "$work/state"/{actors,templates,policies,access,atespaces}/*
pass "unregister setup"
run_unregister || { cat "$work/out"; echo "FAIL: unregister failed" >&2; exit 1; }
expect_calls "delete actor web
delete actor-template web-$t1
" "unregister deletes the actor, then its template"
[ -e "$work/state/atespaces/apps" ] || { echo "FAIL: the hook deleted the atespace, and with it its own role" >&2; exit 1; }

run_unregister || { cat "$work/out"; echo "FAIL: a repeat of unregister failed" >&2; exit 1; }
expect_calls "" "a repeat of unregister finds nothing and succeeds"

# Two actors share an atespace.
printf 'web apps web-%s egress-two
web2 apps web2-%s egress-two
' "$t1" "$t1" >"$work/plan"
touch "$work/state/actors/web" "$work/state/actors/web2" "$work/state/templates/web-$t1" "$work/state/templates/web2-$t1"
run_unregister || { cat "$work/out"; echo "FAIL: unregister of two actors failed" >&2; exit 1; }
expect_calls "delete actor web
delete actor-template web-$t1
delete actor web2
delete actor-template web2-$t1
" "two actors in one atespace are deleted"

# Another agent still uses the atespace: its actor stays.
printf 'web apps web-%s egress-two
' "$t1" >"$work/plan"
touch "$work/state/actors/web" "$work/state/templates/web-$t1" "$work/state/actors/other"
run_unregister || { cat "$work/out"; echo "FAIL: a shared atespace failed the hook" >&2; exit 1; }
expect_calls "delete actor web
delete actor-template web-$t1
" "the actor of another agent stays, and the hook succeeds"

# Any other error fails the hook, so Argo CD does not delete the Application over live objects.
touch "$work/state/fail-delete" "$work/state/actors/web"
if run_unregister; then echo "FAIL: an unexpected error did not fail the hook" >&2; exit 1; fi
expect_calls "" "an error other than NotFound and FailedPrecondition fails the hook"
rm "$work/state/fail-delete"

# An account with no role cannot know what is left. The hook fails, and Argo CD keeps the Application.
rm "$work/state/atespaces/apps"
for exclusive in false true; do
  if EXCLUSIVE_ATESPACES="$exclusive" run_unregister; then echo "FAIL: an account with no role passed for a complete removal" >&2; exit 1; fi
  expect_calls "" "an account with no role in the atespace fails the hook (exclusive: $exclusive)"
  must_match "PermissionDenied" "the hook shows the answer of the server"
done
# No answer from the server is not an answer: the hook logs once, then times out with the error.
touch "$work/state/api-down" "$work/state/atespaces/apps"
if run_unregister; then echo "FAIL: an unavailable server did not fail the hook" >&2; exit 1; fi
must_match "Waiting up to" "a stuck hook logs the wait"
must_match "Last error: .*Unavailable" "a stuck hook logs the last error"
must_match "ate.dev/api-access=true" "a stuck hook names the label that opens the way to the API"
echo "ok: a stuck hook logs the wait and the last error"
rm "$work/state/api-down"

rm -rf "$work/state"/{actors,templates}/*
# An atespace of this agent only: the actors that a client created at run time go too, with their templates and tags.
echo "web-$t1 ACTOR_STATE_RUNNING" >"$work/state/actors/run-time-1"
echo "own-template ACTOR_STATE_SUSPENDED" >"$work/state/actors/run-time-2"
touch "$work/state/templates/web-$t1" "$work/state/templates/own-template" "$work/state/tags/copy" "$work/state/actors/ops.other"
for try in 1 2; do
  EXCLUSIVE_ATESPACES=true run_unregister || { cat "$work/out"; echo "FAIL: unregister of an exclusive atespace failed" >&2; exit 1; }
  if [ "$try" = 1 ]; then
    expect_calls "delete actor run-time-1
delete actor run-time-2
delete actor-template own-template
delete actor-template web-$t1
delete tag copy
" "unregister of an exclusive atespace deletes every actor, then every template and tag"
  fi
done
expect_calls "" "a repeat for an exclusive atespace finds nothing"
[ -e "$work/state/actors/ops.other" ] || { echo "FAIL: unregister deleted an actor of another atespace" >&2; exit 1; }
rm "$work/state/actors/ops.other"
# The Job can stop after each delete. The next try finishes the removal, also when the last one did everything and only
# its report is missing.
for stop in 0 1 2 3; do
  touch "$work/state/tags/copy" "$work/state/templates/own-template"
  echo "own-template ACTOR_STATE_SUSPENDED" >"$work/state/actors/run-time-1"
  echo "$stop" >"$work/state/stop-after"
  status=0
  EXCLUSIVE_ATESPACES=true run_unregister || status=$?
  [ "$status" = "$([ "$stop" = 3 ] && echo 0 || echo 1)" ] || { cat "$work/out"; echo "FAIL: a stop after $stop deletes ended with $status" >&2; exit 1; }
  rm "$work/state/stop-after"
  EXCLUSIVE_ATESPACES=true run_unregister || { cat "$work/out"; echo "FAIL: the try after a stop after $stop deletes failed" >&2; exit 1; }
  [ -z "$(ls "$work/state/actors" "$work/state/templates" "$work/state/tags" | grep -v -e '^$' -e ':$')" ] || { echo "FAIL: objects are left after a stop after $stop deletes" >&2; exit 1; }
  echo "ok: a try after a stop after $stop deletes finishes the removal"
done
# A list that fails must not read as an empty atespace.
touch "$work/state/atespaces/apps" "$work/state/actors/run-time-1" "$work/state/malformed-actor-list"
if EXCLUSIVE_ATESPACES=true run_unregister; then echo "FAIL: a list that is no JSON did not fail the hook" >&2; exit 1; fi
expect_calls "" "a list that cannot be read stops the removal of an exclusive atespace"
rm "$work/state/malformed-actor-list"
# A client that creates an actor after each delete.
touch "$work/state/respawn"
if EXCLUSIVE_ATESPACES=true run_unregister; then echo "FAIL: a client that creates actors did not fail the hook" >&2; exit 1; fi
must_match "FAILED: a client still creates objects" "the hook says why it fails"
echo "ok: an exclusive atespace that a client fills again fails the hook, so it runs again"
rm "$work/state/respawn"; rm -f "$work/state/actors/run-time-1"

# The Job of an agent runs before the operator has made its atespace and granted the role: it waits.
rm -rf "$work/state"/{actors,templates,policies,atespaces}/*
: >"$work/bindings"
echo 3 >"$work/state/deny-atespace"
wait_seconds=30 pass "role that comes later"
expect_calls "create actor-template web-$t1
create actor web web-$t1
create egress-policy web
" "the Job waits for its role, and then registers without creating the atespace"
echo 9999 >"$work/state/deny-atespace"
if run; then echo "FAIL: an account with no role did not fail the Job" >&2; exit 1; fi
must_match "Last error: .*PermissionDenied" "a Job with no role logs the reason"
expect_calls "" "a Job that never gets its role fails and writes nothing"
rm "$work/state/deny-atespace"

# The operator release: no actors, one owner for each atespace.
mv "$work/plan" "$work/plan.saved"
: >"$work/plan"
rm -rf "$work/state"/{atespaces,access}/*
printf 'a owner user:system:serviceaccount:a:a-registration\nb owner user:system:serviceaccount:b:b-registration\n' >"$work/bindings"
operator=true pass "operator"
expect_calls "create atespace a
create access-policy a
create atespace b
create access-policy b
" "the operator creates each atespace and its first binding"
check_access a '.bindings == [{role: "owner", members: ["user:system:serviceaccount:a:a-registration"]}]' "the owner of an atespace is the account of its agent only"
operator=true pass "operator, repeat"
expect_calls "" "a repeat of the operator changes nothing"

# An agent was removed. Its hook may still have to run, so an atespace with objects stays, with its policy.
cp "$work/state/access/a" "$work/a-before"
printf 'b owner user:system:serviceaccount:b:b-registration\n' >"$work/bindings"
echo "t ACTOR_STATE_SUSPENDED" >"$work/state/actors/a.left"
operator=true pass "operator, agent removed"
expect_calls "" "the operator leaves an atespace that is not empty"
cmp -s "$work/a-before" "$work/state/access/a" || { echo "FAIL: the policy of a removed agent changed" >&2; exit 1; }
must_match "Atespace a is not in the list" "the operator names the atespace of a removed agent"
must_match "  owner: user:system:serviceaccount:a:a-registration" "the operator prints the bindings of that atespace"
must_not_match "Atespace b " "the operator names only atespaces that are not in the list"
rm "$work/state/actors/a.left"
operator=true pass "operator, after the hook"
expect_calls "delete atespace a
" "the operator deletes the atespace once it is empty, and keeps the empty one that is listed"
operator=true pass "operator, after the hook, repeat"
expect_calls "" "a second run of the operator finds nothing to delete"
: >"$work/bindings"
operator=true pass "operator, no agents"
expect_calls "delete atespace b
" "the operator needs no agents"
touch "$work/state/atespaces/a"
pass "a release that is not the operator"
expect_calls "" "only the operator deletes atespaces"

# Who can reach an atespace. The owner of an atespace writes its policy, so the operator verifies it after each change.
account() { echo "user:system:serviceaccount:$1"; }
policy_of() { printf '{"bindings":%s,"metadata":{"uid":"p1","version":"1"}}\n' "$2" >"$work/state/access/$1"; touch "$work/state/atespaces/$1"; }
refused() { if operator=true run; then echo "FAIL: $1" >&2; cat "$work/out" >&2; exit 1; fi; }
# An atespace that is not listed, with an account in the namespace of a listed instance.
printf 'b owner %s\n' "$(account b:b-registration)" >"$work/bindings"
echo "t ACTOR_STATE_SUSPENDED" >"$work/state/actors/a.left"
policy_of a "[{\"role\":\"owner\",\"members\":[\"$(account a:a-registration)\"]},{\"role\":\"editor\",\"members\":[\"$(account b:other)\"]}]"
refused "an account in the namespace of a listed instance reaches an atespace that is not listed"
must_match "FAILED: atespace a is not in the list" "the operator names the atespace"
[ "$(sed -n '/^FAILED: atespace a/,$p' "$work/out" | grep -c '^  ')" = 1 ] || { echo "FAIL: the operator does not name exactly one account" >&2; exit 1; }
sed -n '/^FAILED: atespace a/,$p' "$work/out" | grep -qxF "  editor: $(account b:other)" || { echo "FAIL: the operator names the wrong account" >&2; exit 1; }
echo "ok: an instance cannot inherit an atespace with its namespace"
expect_calls "create atespace b
create access-policy b
" "the owners are set before the operator fails"
rm "$work/state/actors/a.left"
operator=true pass "operator, the old atespace is empty"
expect_calls "delete atespace a
" "an empty atespace goes, also with such an account"
# A listed atespace, with accounts outside the namespaces of its owners.
clients="[{\"role\":\"owner\",\"members\":[\"$(account b:b-registration)\"]},{\"role\":\"viewer\",\"members\":[\"$(account b:gate)\",\"$(account runner:start)\",\"user:alice\",\"$(account bb:gate)\"]}]"
policy_of b "$clients"
printf 'b owner %s\nc owner %s\n' "$(account b:b-registration)" "$(account runner:c-registration)" >"$work/bindings"
refused "an account of another namespace reaches a listed atespace"
[ "$(grep '^  ' "$work/out" | sort)" = "$(printf '  viewer: %s\n' "$(account bb:gate)" "$(account runner:start)" user:alice | sort)" ] || { echo "FAIL: the operator names the wrong accounts" >&2; cat "$work/out" >&2; exit 1; }
echo "ok: the operator names each account outside the namespace of the instance, also one in the namespace of another instance"
printf 'b viewer %s\n' "$(account runner:start)" user:alice >>"$work/bindings"
printf 'b editor %s\nc viewer %s\n' "$(account bb:gate)" "$(account bb:gate)" >>"$work/bindings"
refused "an account that has a role that the bindings do not name"
[ "$(grep '^  ' "$work/out")" = "  viewer: $(account bb:gate)" ] || { echo "FAIL: a name in the bindings counts for another role or atespace" >&2; cat "$work/out" >&2; exit 1; }
printf 'b viewer %s\n' "$(account bb:gate)" >>"$work/bindings"
operator=true pass "operator, named clients"
echo "ok: an account that the bindings of the operator name passes"
rm -f "$work/state/atespaces"/* "$work/state/access"/*
touch "$work/state/atespaces/a"

# The owners are exact. The old account of an agent that moved to another namespace loses everything that it had or wrote.
policy() { printf '{"bindings":%s,"metadata":{"uid":"p1","version":"1"}}\n' "$1" >"$work/state/access/a"; }
printf 'a owner user:system:serviceaccount:a:new\n' >"$work/bindings"
policy '[{"role":"owner","members":["user:old"]},{"role":"editor","members":["user:old-idle-suspend"]}]'
operator=true pass "operator, agent moved"
expect_calls "update access-policy a
" "the operator replaces the owner of an agent that moved"
check_access a '.bindings == [{role: "owner", members: ["user:system:serviceaccount:a:new"]}]' "the old account and the roles that it wrote are gone"
# A second owner that someone added goes, with its other roles. The bindings of the agent stay.
policy '[{"role":"viewer","members":["user:extra"]},{"role":"editor","members":["user:extra","user:system:serviceaccount:a:start"]},{"role":"owner","members":["user:system:serviceaccount:a:new","user:extra"]}]'
operator=true pass "operator, extra owner"
check_access a '.bindings == [{role: "owner", members: ["user:system:serviceaccount:a:new"]}, {role: "editor", members: ["user:system:serviceaccount:a:start"]}]' "an extra owner loses every role, and the other clients keep theirs"
operator=true pass "operator, exact owners"
expect_calls "" "the right owners change nothing"
# A policy with no owner: an agent that was a bootstrap owner wrote it. Its clients keep their roles.
policy '[{"role":"editor","members":["user:system:serviceaccount:a:start"]}]'
operator=true pass "operator, no owner yet"
check_access a '.bindings == [{role: "owner", members: ["user:system:serviceaccount:a:new"]}, {role: "editor", members: ["user:system:serviceaccount:a:start"]}]' "the first owner takes no role from the clients"
# The owner writes a binding between the read and the update of the operator.
policy '[{"role":"owner","members":["user:old"]}]'
touch "$work/state/race-update"
operator=true pass "operator, aborted update"
check_access a '.bindings == [{role: "owner", members: ["user:system:serviceaccount:a:new"]}, {role: "editor", members: ["user:system:serviceaccount:a:other"]}]' "an aborted update reads the policy again"
# Only the operator removes anyone.
policy '[{"role":"owner","members":["user:old"]}]'
pass "owner binding of another release"
check_access a '.bindings == [{role: "owner", members: ["user:old", "user:system:serviceaccount:a:new"]}]' "a release that is not the operator adds and removes nobody"
printf 'a owner user:system:serviceaccount:a:new\na editor user:system:serviceaccount:a:start\n' >"$work/bindings"
operator=true pass "operator with a client"
check_access a '.bindings == [{role: "owner", members: ["user:system:serviceaccount:a:new"]}, {role: "editor", members: ["user:system:serviceaccount:a:start"]}]' "the operator sets the owners and adds the other roles"

# The global policy covers every atespace. The operator writes none, so any member in it fails the Job, after the owners.
policy '[{"role":"owner","members":["user:old"]}]'
printf '{"bindings":[{"role":"viewer","members":["user:x"]},{"role":"owner","members":["user:left-over"]}]}\n' >"$work/state/access/_global"
if operator=true run; then echo "FAIL: a foreign global binding did not fail the operator" >&2; exit 1; fi
must_match "owner: user:left-over" "the operator names the global owner"
must_match "viewer: user:x" "the operator names the global viewer"
check_access a '.bindings[0].members == ["user:system:serviceaccount:a:new"]' "the owners are set before the operator fails"
pass "global policy, other release"
echo '{"bindings":[{"role":"viewer"}]}' >"$work/state/access/_global"
operator=true pass "operator, empty global policy"
echo "ok: only a member in the global policy fails the operator"
rm "$work/state/access/_global"
mv "$work/plan.saved" "$work/plan"

# Unregister of a template-only entry: there is no actor, so the hook deletes the template.
printf 'web apps web-%s egress-two template
' "$t1" >"$work/plan"
rm -rf "$work/state"/{actors,templates}/*
touch "$work/state/atespaces/apps" "$work/state/templates/web-$t1"
run_unregister || { cat "$work/out"; echo "FAIL: unregister of a template-only entry failed" >&2; exit 1; }
expect_calls "delete actor-template web-$t1
" "unregister of a template-only entry deletes its template, and no actor"
printf 'web apps web-%s egress-two template-no-golden
' "$t1" >"$work/plan"
rm -rf "$work/state"/{actors,templates}/*
touch "$work/state/atespaces/apps" "$work/state/templates/web-$t1"
run_unregister || { cat "$work/out"; echo "FAIL: unregister of a template-only entry without a golden snapshot failed" >&2; exit 1; }
expect_calls "delete actor-template web-$t1
" "unregister of a template-only entry without a golden snapshot does the same"
# The client of such an entry made this actor. The hook finds it only in the list of the atespace.
touch "$work/state/templates/web-$t1"
echo "web-$t1 ACTOR_STATE_RUNNING" >"$work/state/actors/made-by-a-client"
EXCLUSIVE_ATESPACES=true run_unregister || { cat "$work/out"; echo "FAIL: unregister of a template-only entry with the actor of a client failed" >&2; exit 1; }
expect_calls "delete actor made-by-a-client
delete actor-template web-$t1
" "unregister of a template-only entry in an exclusive atespace deletes the actor of a client too"

# Two agents share an atespace. Each has its own plan, as each release has its own ConfigMap.
# Syncs repeat, and the unregister of one agent leaves the other agent as it was.
agent() {
  local name="$1" template="$2" host="$3"
  mkdir -p "$work/actors/$name"
  printf '%s apps %s-%s egress-%s\n' "$name" "$name" "$template" "$host" >"$work/plan-$name"
  printf '%s-%s' "$name" "$template" >"$work/actors/$name/template-name"
  printf 'egress-%s' "$host" >"$work/actors/$name/egress-hash"
  printf 'metadata:\n  atespace: apps\n  name: %s-%s\n' "$name" "$template" >"$work/actors/$name/template.yaml"
  printf '{"metadata":{"atespace":"apps","name":"default"},"rules":[{"https":{"hostnames":["%s"]}}]}' "$host" >"$work/actors/$name/egress-policy.json"
}
rm -rf "$work/state"/{actors,templates,policies,access,atespaces}/* "$work/actors/web2"
: >"$work/bindings"
agent web "$t1" one
agent web2 "$t1" one
plan_file="$work/plan-web" pass "agent web"
plan_file="$work/plan-web2" pass "agent web2"
expect_calls "create actor-template web2-$t1
create actor web2 web2-$t1
create egress-policy web2
" "the second agent registers its own template, actor and egress policy next to the first"
plan_file="$work/plan-web" pass "agent web, repeat"
expect_calls "" "a repeated sync of the first agent changes nothing"
plan_file="$work/plan-web2" pass "agent web2, repeat"
expect_calls "" "a repeated sync of the second agent changes nothing"

# The plans agree with what each agent created: template, egress hash and the policy on the server.
for agent_name in web web2; do
  read -r got_template _ <"$work/state/actors/$agent_name"
  [ "$got_template" = "$agent_name-$t1" ] || { echo "FAIL: $agent_name uses $got_template, the plan says $agent_name-$t1" >&2; exit 1; }
  [ "$(cat "$work/actors/$agent_name/template-name")" = "$got_template" ] || { echo "FAIL: the ConfigMap of $agent_name differs from the actor" >&2; exit 1; }
  jq -e '.rules[0].https.hostnames == ["one"]' "$work/state/policies/$agent_name" >/dev/null || { echo "FAIL: the egress policy of $agent_name differs from its egress hash input" >&2; exit 1; }
done
echo "ok: the actor and the plan of each agent agree on template and egress policy"

# Removing one agent: its actor and template go, and the other agent and the shared atespace stay.
plan_file="$work/plan-web" run_unregister || { cat "$work/out"; echo "FAIL: unregister of one agent failed" >&2; exit 1; }
expect_calls "delete actor web
delete actor-template web-$t1
" "unregister deletes only the named agent"
[ -e "$work/state/actors/web2" ] && [ -e "$work/state/templates/web2-$t1" ] && [ -e "$work/state/policies/web2" ] && [ -e "$work/state/atespaces/apps" ] || { echo "FAIL: unregister of web touched web2 or the shared atespace" >&2; exit 1; }
echo "ok: the other agent and the shared atespace are unchanged"
plan_file="$work/plan-web2" pass "agent web2, after removal of web"
expect_calls "" "the other agent syncs with no change after the removal"
plan_file="$work/plan-web" run_unregister || { cat "$work/out"; echo "FAIL: repeat of unregister failed" >&2; exit 1; }
expect_calls "" "a repeat of the unregister of the removed agent changes nothing"

# The egress policy: a missing policy is created, and a failed read fails the Job. It never reads as success.
rm -rf "$work/state"/{actors,templates,policies,access,atespaces}/*
: >"$work/bindings"
configure "$t1" two
pass "egress read, setup"
touch "$work/state/fail-policy-read"
configure "$t1" three
if run; then echo "FAIL: a failed read of the egress policy did not fail the Job" >&2; exit 1; fi
grep -q "control plane busy" "$work/out"
expect_calls "" "a failed read of the egress policy fails the Job and changes nothing"
rm "$work/actors/web/egress-policy.json"
if run; then echo "FAIL: a failed read of the egress policy did not fail the Job when no rules are planned" >&2; exit 1; fi
expect_calls "" "a failed read fails the Job when no rules are planned, and the policy stays"
rm "$work/state/fail-policy-read"
configure "$t1" two
rm "$work/state/policies/web"
touch "$work/state/policy-notfound"
pass "egress missing, NotFound"
expect_calls "create egress-policy web
" "a missing policy that the server answers with NotFound is created"
rm "$work/state/policies/web" "$work/actors/web/egress-policy.json"
pass "egress missing, no rules planned"
expect_calls "" "a missing policy with no rules planned needs nothing"
rm "$work/state/policy-notfound"

# A list that fails stops the sync before it deletes a template.
configure "$t2" two
rm -f "$work/state/templates"/* "$work/state/policies"/*
echo "web-$t2 ACTOR_STATE_SUSPENDED" >"$work/state/actors/web"
touch "$work/state/templates/web-$t1" "$work/state/templates/web-$t2" "$work/state/fail-list-actors"
if run; then echo "FAIL: a failed list of actors did not fail the sync" >&2; exit 1; fi
expect_calls "create egress-policy web
" "a failed list of actors stops the sync before any template delete"
[ -e "$work/state/templates/web-$t1" ] || { echo "FAIL: a template was deleted on a failed list" >&2; exit 1; }
rm "$work/state/fail-list-actors"
touch "$work/state/fail-list-templates"
if run; then echo "FAIL: a failed list of templates did not fail the sync" >&2; exit 1; fi
expect_calls "" "a failed list of templates stops the sync before any template delete"
rm "$work/state/fail-list-templates"

# The check for a template in use reads the atespace of the entry. An actor of another atespace is not seen. That is
# a limit: the Job holds roles in its own atespaces only, so it cannot list the others.
echo "web-$t1 ACTOR_STATE_RUNNING" >"$work/state/actors/other.session-1"
pass "actor in another atespace"
expect_calls "delete actor-template web-$t1
" "the in-use check reads one atespace: an actor of another atespace does not keep a template"
rm "$work/state/actors/other.session-1"

# Unregister: it takes a fresh list of the actors after its own delete, and it keeps a template that an actor uses.
rm -rf "$work/state"/{actors,templates,policies,access,atespaces}/*
printf 'web apps web-%s egress-two template\n' "$t1" >"$work/plan"
touch "$work/state/atespaces/apps" "$work/state/templates/web-$t1"
echo "web-$t1 ACTOR_STATE_RUNNING" >"$work/state/actors/session-1"
run_unregister || { cat "$work/out"; echo "FAIL: unregister of a template that another client uses failed" >&2; exit 1; }
expect_calls "" "unregister keeps a template that an actor of another client uses, and the atespace"
grep -q "Keep old template apps/web-$t1" "$work/out"
rm "$work/state/actors/session-1"
run_unregister || { cat "$work/out"; echo "FAIL: unregister of a free template failed" >&2; exit 1; }
expect_calls "delete actor-template web-$t1
" "unregister deletes the template once no actor uses it"

printf 'web apps web-%s egress-two\n' "$t1" >"$work/plan"
touch "$work/state/atespaces/apps" "$work/state/actors/web" "$work/state/templates/web-$t1" "$work/state/fail-list-actors"
if run_unregister; then echo "FAIL: a failed list of actors did not fail unregister" >&2; exit 1; fi
expect_calls "delete actor web
" "a failed list of actors fails unregister before it deletes a template"
[ -e "$work/state/templates/web-$t1" ] || { echo "FAIL: unregister deleted a template on a failed list" >&2; exit 1; }
rm "$work/state/fail-list-actors"
touch "$work/state/actors/web" "$work/state/fail-list-templates"
if run_unregister; then echo "FAIL: a failed list of templates did not fail unregister" >&2; exit 1; fi
expect_calls "delete actor web
" "a failed list of templates fails unregister before it deletes a template"
rm "$work/state/fail-list-templates"
run_unregister || { cat "$work/out"; echo "FAIL: the retry of unregister failed" >&2; exit 1; }
expect_calls "delete actor-template web-$t1
" "the retry of unregister finishes the removal"

# An actor of another client has the name of the entry and uses its template. The hook never deletes that actor,
# because a template-only entry has none. So it keeps the template, and does not skip an actor by its name.
rm -rf "$work/state"/{actors,templates,policies,access,atespaces}/*
printf 'web apps web-%s egress-two template\n' "$t1" >"$work/plan"
touch "$work/state/atespaces/apps" "$work/state/templates/web-$t1"
echo "web-$t1 ACTOR_STATE_SUSPENDED" >"$work/state/actors/web"
run_unregister || { cat "$work/out"; echo "FAIL: unregister of a template-only entry with a same-name actor failed" >&2; exit 1; }
expect_calls "" "unregister of a template-only entry keeps the template of a surviving actor that has the name of the entry"
[ -e "$work/state/actors/web" ] || { echo "FAIL: unregister deleted the actor of another client" >&2; exit 1; }

# Two agents with long names share the first 52 characters, so their templates match the same pattern.
rm -rf "$work/state"/{actors,templates,policies,access,atespaces}/*
agent_a="${long}1"
agent_b="${long}2"
tmpl_a="${agent_a:0:52}-1111111111"
tmpl_b="${agent_b:0:52}-2222222222"
agent_raw() {
  local name="$1" template="$2"
  mkdir -p "$work/actors/$name"
  printf '%s apps %s egress-one\n' "$name" "$template" >"$work/plan-$name"
  printf '%s' "$template" >"$work/actors/$name/template-name"
  printf 'egress-one' >"$work/actors/$name/egress-hash"
  printf 'metadata:\n  atespace: apps\n  name: %s\n' "$template" >"$work/actors/$name/template.yaml"
  printf '{"metadata":{"atespace":"apps","name":"default"},"rules":[{"https":{"hostnames":["one"]}}]}' >"$work/actors/$name/egress-policy.json"
}
agent_raw "$agent_a" "$tmpl_a"
agent_raw "$agent_b" "$tmpl_b"
plan_file="$work/plan-$agent_a" pass "long agent a"
plan_file="$work/plan-$agent_b" pass "long agent b"
expect_calls "create actor-template $tmpl_b
create actor $agent_b $tmpl_b
create egress-policy $agent_b
" "the sync of the second agent leaves the template of the first, which has the same prefix"
plan_file="$work/plan-$agent_a" pass "long agent a, repeat"
expect_calls "" "the repeat of the first agent leaves the template of the second"
plan_file="$work/plan-$agent_a" run_unregister || { cat "$work/out"; echo "FAIL: unregister of a long-named agent failed" >&2; exit 1; }
expect_calls "delete actor $agent_a
delete actor-template $tmpl_a
" "unregister of the first agent leaves the template and the actor of the second"
[ -e "$work/state/templates/$tmpl_b" ] && [ -e "$work/state/actors/$agent_b" ] || { echo "FAIL: unregister touched the agent with the same prefix" >&2; exit 1; }

# Several actors wait on a deleting actor: the first timeout holds it, the later waits do not add to the time,
# and the other actors and the bindings still go on.
rm -rf "$work/state"/{actors,templates,policies,access,atespaces}/*
touch "$work/state/atespaces/apps"
agent web "$t1" one
agent web2 "$t1" one
agent web3 "$t1" one
cat "$work/plan-web" "$work/plan-web2" "$work/plan-web3" >"$work/plan"
touch "$work/state/templates/web-$t1" "$work/state/templates/web2-$t1"
echo "web-$t1 ACTOR_STATE_DELETING" >"$work/state/actors/web"
echo "web2-$t1 ACTOR_STATE_DELETING" >"$work/state/actors/web2"
printf 'ops editor %s\n' "$member" >"$work/bindings"
start=$SECONDS
if wait_seconds=2 run; then echo "FAIL: stuck actors did not fail the Job" >&2; exit 1; fi
[ $((SECONDS - start)) -le 4 ] || { echo "FAIL: the waits added up to $((SECONDS - start)) seconds" >&2; exit 1; }
[ "$(grep -c "Waiting up to" "$work/out")" = 1 ] || { echo "FAIL: each stuck actor waited the full time" >&2; cat "$work/out" >&2; exit 1; }
[ "$(grep -c "still deleting" "$work/out")" -ge 2 ]
must_match "apps/web: " "the first stuck actor is named"
must_match "apps/web2: " "the second stuck actor is named"
expect_calls "create actor-template web3-$t1
create actor web3 web3-$t1
create egress-policy web3
create atespace ops
create access-policy ops
" "stuck actors are held, and the other actor and the binding are still reconciled"
[ -e "$work/state/actors/web" ] && [ -e "$work/state/actors/web2" ] || { echo "FAIL: a stuck actor was deleted" >&2; exit 1; }

# The server runs a golden actor for each template, in the atespace of the template, and names it after the uid of
# the template. It is no user of the template, so a failed or running build does not keep an older template. An
# ordinary actor of the same template is a user. The Job ignores a reference only when the actor name is the uid.
rm -rf "$work/state"/{actors,templates,policies,access,atespaces}/*
: >"$work/bindings"
configure "$t2" two
touch "$work/state/templates/web-$t1"
echo "web-$t2 ACTOR_STATE_SUSPENDED" >"$work/state/actors/web"
pass "golden setup"
touch "$work/state/templates/web-$t1"
echo "web-$t1 ACTOR_STATE_CRASHED" >"$work/state/actors/uid-web-$t1"
pass "golden actor, failed build"
expect_calls "delete actor-template web-$t1
" "the golden actor of a failed build does not keep its template"
touch "$work/state/templates/web-$t1"
echo "web-$t1 ACTOR_STATE_RUNNING" >"$work/state/actors/uid-web-$t1"
pass "golden actor, build in progress"
expect_calls "delete actor-template web-$t1
" "the golden actor of a build in progress does not keep its template"
touch "$work/state/templates/web-$t1"
echo "web-$t1 ACTOR_STATE_RUNNING" >"$work/state/actors/uid-web-$t1"
echo "web-$t1 ACTOR_STATE_SUSPENDED" >"$work/state/actors/session-1"
pass "golden actor and a user"
expect_calls "" "an ordinary actor of the same template still keeps it, next to the golden actor"
grep -q "Keep old template apps/web-$t1" "$work/out"
rm "$work/state/actors/session-1"
echo "web-$t1 ACTOR_STATE_SUSPENDED" >"$work/state/actors/uid-web-$t2"
pass "actor named after another template"
expect_calls "" "an actor named after the uid of another template is a user"
rm "$work/state/actors/uid-web-$t2"
touch "$work/state/no-template-uid"
pass "template without uid"
expect_calls "" "a template list with no uid keeps the template: the Job cannot tell the golden actor from a user"
rm "$work/state/no-template-uid"
printf 'web apps web-%s egress-two template\n' "$t1" >"$work/plan"
rm -f "$work/state/actors/web"
run_unregister || { cat "$work/out"; echo "FAIL: unregister with a golden actor failed" >&2; exit 1; }
expect_calls "delete actor-template web-$t1
" "unregister deletes the template that only a golden actor references"
rm -f "$work/state/actors/uid-web-$t1"

# Two atespaces: every verb reads and writes inside the atespace of its entry, and the removal of one agent leaves the other.
rm -rf "$work/state"/{actors,templates,policies,access,atespaces}/*
agent_space() {
  local space="$1" name="$2" template="$3" host="$4" mode="${5:-cold}"
  mkdir -p "$work/actors/$name"
  printf '%s %s %s-%s egress-%s %s\n' "$name" "$space" "$name" "$template" "$host" "$mode" >"$work/plan-$name"
  printf '%s-%s' "$name" "$template" >"$work/actors/$name/template-name"
  printf 'egress-%s' "$host" >"$work/actors/$name/egress-hash"
  printf 'metadata:\n  atespace: %s\n  name: %s-%s\n' "$space" "$name" "$template" >"$work/actors/$name/template.yaml"
  printf '{"metadata":{"atespace":"%s","name":"default"},"rules":[{"https":{"hostnames":["%s"]}}]}' "$space" "$host" >"$work/actors/$name/egress-policy.json"
}
agent_space apps web "$t1" one
agent_space other web2 "$t1" one
plan_file="$work/plan-web" pass "two atespaces, web"
plan_file="$work/plan-web2" pass "two atespaces, web2"
expect_calls "create atespace other
create actor-template web2-$t1 @other
create actor web2 web2-$t1 @other
create egress-policy web2 @other
" "an agent of another atespace registers inside its own atespace"
plan_file="$work/plan-web" pass "two atespaces, repeat web"
expect_calls "" "a repeat of the first atespace changes nothing"
plan_file="$work/plan-web2" pass "two atespaces, repeat web2"
expect_calls "" "a repeat of the second atespace changes nothing"
echo "web2-$t1 ACTOR_STATE_CRASHED" >"$work/state/actors/other.web2"
plan_file="$work/plan-web2" pass "two atespaces, revert"
expect_calls "revert actor web2 @other
" "a revert goes to the atespace of the entry"
agent_space other web2 "$t2" one
echo "web2-$t1 ACTOR_STATE_SUSPENDED" >"$work/state/actors/other.web2"
plan_file="$work/plan-web2" pass "two atespaces, update"
expect_calls "create actor-template web2-$t2 @other
update actor web2 web2-$t2 @other
delete actor-template web2-$t1 @other
" "an update and the cleanup go to the atespace of the entry"
agent_space other web2 "$t2" one warm
echo "web2-$t2 ACTOR_STATE_SUSPENDED" >"$work/state/actors/other.web2"
plan_file="$work/plan-web2" pass "two atespaces, resume"
expect_calls "resume actor web2 @other
" "a resume goes to the atespace of the entry"
[ "$(cat "$work/state/actors/web")" = "web-$t1 ACTOR_STATE_SUSPENDED" ] || { echo "FAIL: the actor of the first atespace changed" >&2; exit 1; }
plan_file="$work/plan-web" run_unregister || { cat "$work/out"; echo "FAIL: unregister in the first atespace failed" >&2; exit 1; }
expect_calls "delete actor web
delete actor-template web-$t1
" "unregister in the first atespace deletes only its own objects"
[ -e "$work/state/actors/other.web2" ] && [ -e "$work/state/templates/other.web2-$t2" ] && [ -e "$work/state/policies/other.web2" ] && [ -e "$work/state/atespaces/other" ] || { echo "FAIL: unregister touched the other atespace" >&2; exit 1; }
plan_file="$work/plan-web2" run_unregister || { cat "$work/out"; echo "FAIL: unregister in the second atespace failed" >&2; exit 1; }
expect_calls "delete actor web2 @other
delete actor-template web2-$t2 @other
" "unregister in the second atespace deletes only its own objects"

# A long list. The Job passes the lists to jq through files, because one argument of the command line has a size limit.
rm -rf "$work/state"/{actors,templates,policies,access,atespaces}/*
: >"$work/bindings"
configure "$t2" two
touch "$work/state/templates/web-$t1"
echo "web-$t2 ACTOR_STATE_SUSPENDED" >"$work/state/actors/web"
pass "large list, setup"
echo 3000 >"$work/state/big-template-list"
touch "$work/state/templates/web-$t1"
echo "web-$t1 ACTOR_STATE_RUNNING" >"$work/state/actors/uid-web-$t1"
echo "web-$t1 ACTOR_STATE_SUSPENDED" >"$work/state/actors/session-1"
pass "large list, a golden actor and a real reference"
expect_calls "" "a long template list, a golden actor and a real reference: the template stays"
[ "$(cat "$work/state/list-bytes")" -gt 291800 ] || { echo "FAIL: the list is only $(cat "$work/state/list-bytes") bytes" >&2; exit 1; }
rm "$work/state/actors/session-1"
pass "large list, the golden actor only"
expect_calls "delete actor-template web-$t1
" "a long template list: the template that only the golden actor references is deleted"
printf 'web apps web-%s egress-two\n' "$t1" >"$work/plan"
touch "$work/state/templates/web-$t1"
echo "web-$t1 ACTOR_STATE_SUSPENDED" >"$work/state/actors/session-1"
run_unregister || { cat "$work/out"; echo "FAIL: unregister with a long list failed" >&2; exit 1; }
expect_calls "delete actor web
" "unregister with a long list keeps the template that a real actor uses"
rm "$work/state/big-template-list" "$work/state/actors/session-1"

# A list that cannot be read, or is not what the Job expects, stops the sync and the hook before any template delete.
configure "$t2" two
rm -f "$work/state/templates"/*
touch "$work/state/templates/web-$t2"
echo "web-$t2 ACTOR_STATE_SUSPENDED" >"$work/state/actors/web"
pass "malformed lists, setup"
touch "$work/state/templates/web-$t1"
for flag in malformed-template-list malformed-actor-list null-actor-list empty-template-list block-write; do
  touch "$work/state/$flag"
  if run; then echo "FAIL: $flag did not fail the sync" >&2; cat "$work/out" >&2; exit 1; fi
  expect_calls "" "$flag stops the sync before any template delete"
  [ -e "$work/state/templates/web-$t1" ] || { echo "FAIL: $flag lost a template" >&2; exit 1; }
  rm "$work/state/$flag"
done
printf 'web apps web-%s egress-two\n' "$t1" >"$work/plan"
for flag in malformed-template-list malformed-actor-list null-actor-list empty-template-list block-write; do
  touch "$work/state/$flag" "$work/state/actors/web"
  if run_unregister; then echo "FAIL: $flag did not fail unregister" >&2; cat "$work/out" >&2; exit 1; fi
  expect_calls "delete actor web
" "$flag stops unregister before any template delete"
  [ -e "$work/state/templates/web-$t1" ] || { echo "FAIL: $flag lost a template in unregister" >&2; exit 1; }
  rm "$work/state/$flag"
done
