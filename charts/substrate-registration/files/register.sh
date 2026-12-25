#!/usr/bin/env bash
# Registers the actors of the substrate-actor chart in a running control plane.
#
# Why a script: ActorTemplates, Actors and EgressPolicies are rows in the control
# plane database, not Kubernetes resources. Only `kubectl ate` writes them, and no
# declarative tool reconciles them. Each step reads the live state first, so a
# repeat run on unchanged input makes no change.
#
# /scripts/bindings holds one line for each member of an access binding: atespace, role and member.
# With the argument "unregister" it removes them instead (see unregister below).
# Input: /scripts/plan holds one line for each actor: name, atespace, template
# name, egress hash and the mode: warm, cold, template or template-no-golden. /actors/<name>/ holds template-name,
# egress-hash, template.yaml and, if the actor has egress rules, egress-policy.json.
# The template name carries a hash of the template. A different name on a live
# actor means the actor must move to a new template. The egress policy has no
# name hash: the script compares it with the live policy and updates it in place.
# A template-only entry (mode "template") registers its template and waits for the golden
# snapshot. It creates no actor and no egress policy: another client creates the actors.
# With the mode "template-no-golden" the server builds no golden snapshot, so there is nothing to wait for.
#
# A sync never deletes an actor, and it never deletes a template that an actor uses. The state of an
# actor decides what a sync does when the template of the plan differs from the template of the actor:
#   missing    create the actor.
#   unknown    hold it before anything else (no state, or ACTOR_STATE_UNSPECIFIED), whatever the template.
#   suspended  prove the new template, then move the actor in place. The server proves a template: it starts a golden actor
#              from it and takes a snapshot. If that fails, as with an image that cannot be pulled, hold the actor: it
#              keeps working on its old template. If the server refuses the move, read the actor again: it may be busy now.
#              If it is still suspended, hold it: the actor keeps its template and state.
#   crashed    revert it to its latest durable snapshot, if any, then read it again and act on the new state. If the server
#              refuses, read it again. If it is still crashed, hold it.
#   reverting  repeat the idempotent revert to finish an interrupted request, then read the actor again.
#   deleting   wait, with a limit, until the delete is done, then create the actor. A sync sends no delete.
#   other      busy (for example running): leave it. A later sync moves it once it is suspended.
# A held or busy actor stays as it is, with its egress policy and its templates, and the Job fails
# with the reason after the other actors and the bindings are done. A wait that times out holds the actor and
# does not stop the Job. Only "unregister" deletes actors: those of its own plan, or every actor of its atespaces when
# EXCLUSIVE_ATESPACES is true. Every step reads the live state first and a retry is safe.
#
# Rights: only a global owner can create an atespace. The operator release (OPERATOR=true) creates each one and sets its
# owners to exactly those of /scripts/bindings. So the Job of an agent waits for that role, and never needs a right
# outside its own atespace. The operator also deletes each atespace that /scripts/bindings does not list, if it is empty.
# It fails when an account can reach an atespace that it must not reach (see verify_atespaces and verify_global_policy).
#
# Every call goes to the Service of the API. Without --endpoint, kubectl ate forwards a port to a pod, and the right to
# do that reaches every pod of the control plane, also the listeners of the egress gateway that trust each caller.
#
# A template is kept while an actor of the same atespace uses it. The check lists the actors of the atespace of
# the entry. It does not list other atespaces, because the Job holds roles in the atespaces of its own entries and
# the chart does not widen them for this check. An actor of another atespace that uses a template of this
# atespace is not seen.
set -euo pipefail

NS="${SUBSTRATE_NAMESPACE:-ate-system}"
ACTORS_DIR="${ACTORS_DIR:-/actors}"
PLAN="${PLAN:-/scripts/plan}"
BINDINGS="${BINDINGS:-/scripts/bindings}"
TOKEN_FILE="${TOKEN_FILE:-/var/run/ate/token}"
EXCLUSIVE_ATESPACES="${EXCLUSIVE_ATESPACES:-false}"
OPERATOR="${OPERATOR:-false}"
WAIT_SECONDS="${WAIT_SECONDS:-900}"
ACTOR_DATA_WAIT_SECONDS="${ACTOR_DATA_WAIT_SECONDS:-300}"
POLL_SECONDS="${POLL_SECONDS:-5}"
WORK="$(mktemp -d)"
export ATE_NAMESPACE="$NS"

BUSY=()
HELD=()
FAILED=0
SETTLED=1
DELETED=0
TRANSIENT_TIMED_OUT=0
SEEN_ATESPACES=" "
LAST_ERROR=""
GOLDEN_ERROR=""

# The Job does not try again after this exit code (see podFailurePolicy in job.yaml).
EXIT_NO_ACTOR_DATA=3

log() { printf '%s\n' "$*"; }
# --preview lets the client use the preview features that the server enables. The template
# of the substrate-actor chart names its own snapshot location, which needs the gate
# PerTemplateSnapshotLocation on the server and the client flag.
ate() { kubectl-ate --preview --endpoint "dns:///api.$NS.svc:443" --token-file "$TOKEN_FILE" "$@"; }

# Fails with the error text, except when the error says the object is missing.
# The text of a gRPC status error holds its code. Only stdout is parsed as JSON.
fetch() {
  if FETCHED=$(ate "$@" -o json 2>"$WORK/stderr"); then
    return 0
  fi
  case "$(cat "$WORK/stderr")" in
    *NotFound*) return 1 ;;
  esac
  cat "$WORK/stderr" >&2
  exit 1
}

# Runs a create command and accepts "already exists", which a parallel run can cause.
create() {
  local out
  if ! out=$(ate create "$@" 2>&1); then
    case "$out" in
      *AlreadyExists*) return 0 ;;
    esac
    printf '%s\n' "$out" >&2
    exit 1
  fi
  log "$out"
}

wait_until() {
  local what="$1" deadline=$((SECONDS + WAIT_SECONDS)) waiting=0
  shift
  until "$@"; do
    if [ "$waiting" = 0 ]; then
      log "Waiting up to $WAIT_SECONDS seconds: $what"
      waiting=1
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "Timed out after $WAIT_SECONDS seconds: $what"
      [ -z "$LAST_ERROR" ] || log "Last error: $LAST_ERROR"
      case "$LAST_ERROR" in *Unavailable* | *DeadlineExceeded*)
        log "If ate-api-server is ready, verify that this namespace has the label ate.dev/api-access=true. Without it, a NetworkPolicy drops the calls."
        ;;
      esac
      exit "${TIMEOUT_EXIT_CODE:-1}"
    fi
    sleep "$POLL_SECONDS"
  done
}

# Waits for a state that another client or an earlier run is changing. On a timeout it returns 1, and the caller
# holds the actor, so the other actors and the bindings still go on. After one timeout the later waits make one
# check each, so a stuck cluster does not run the Job past its time limit.
wait_transient() {
  local what="$1" deadline
  shift
  if "$@"; then return 0; fi
  if [ "$TRANSIENT_TIMED_OUT" = 1 ]; then return 1; fi
  deadline=$((SECONDS + WAIT_SECONDS))
  log "Waiting up to $WAIT_SECONDS seconds: $what"
  until "$@"; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "Timed out after $WAIT_SECONDS seconds: $what"
      [ -z "$LAST_ERROR" ] || log "Last error: $LAST_ERROR"
      TRANSIENT_TIMED_OUT=1
      return 1
    fi
    sleep "$POLL_SECONDS"
  done
}

# Reads an atespace and sets ATESPACE to found, missing or denied. It fails when the server gives none of these answers.
# An account with no role in an atespace gets PermissionDenied, also when the atespace does not exist.
read_atespace() {
  ATESPACE=found
  LAST_ERROR=$(ate get atespace "$1" -o json 2>&1 >/dev/null) || case "$LAST_ERROR" in
    *NotFound*) ATESPACE=missing ;;
    *PermissionDenied*) ATESPACE=denied ;;
    *) return 1 ;;
  esac
}

# The ConfigMap of the substrate-actor chart is current when it holds the expected hashes.
actor_data_current() {
  [ "$(cat "$ACTORS_DIR/$1/template-name" 2>/dev/null)" = "$2" ] &&
    [ "$(cat "$ACTORS_DIR/$1/egress-hash" 2>/dev/null)" = "$3" ]
}

atespace_ready() {
  read_atespace "$1" || return 1
  case "$ATESPACE" in
    denied) return 1 ;;
    missing)
      log "Create atespace $1"
      create atespace "$1"
      ;;
  esac
}

ensure_atespace() {
  case "$SEEN_ATESPACES" in *" $1 "*) return 0 ;; esac
  SEEN_ATESPACES="$SEEN_ATESPACES$1 "
  wait_until "ate-api-server answers, and this account has a role in atespace $1" atespace_ready "$1"
}

# The server never builds a failed golden snapshot again. So a template whose build failed in an earlier run is made
# again, unless an actor uses it: the cause can be gone, for example a registry that did not answer.
ensure_template() {
  local actor="$1" atespace="$2" template="$3" in_use
  if golden_snapshot_done "$atespace" "$template" && [ -n "$GOLDEN_ERROR" ]; then
    # A plain assignment, so a failed list stops the script instead of reading as "no actor".
    in_use=$(templates_in_use "$atespace")
    if grep -qxF -- "$template" <<<"$in_use"; then return 0; fi
    log "Make template $atespace/$template again. The last build of its golden snapshot failed: $GOLDEN_ERROR"
    delete_template "$template" "$atespace"
  fi
  if ! fetch get actor-template "$template" -a "$atespace"; then
    log "Create template $atespace/$template"
    create actor-template -f "$ACTORS_DIR/$actor/template.yaml"
  fi
}

# Brings the egress policy of the actor to the rules in the ConfigMap, in place.
reconcile_egress_policy() {
  local actor="$1" atespace="$2" desired="$ACTORS_DIR/$actor/egress-policy.json" live
  # A missing policy is an empty result or NotFound. Any other failure stops the Job: it must not read as "missing".
  if ! live=$(ate get egress-policy "$actor" -a "$atespace" -o json 2>"$WORK/stderr"); then
    case "$(cat "$WORK/stderr")" in
      *NotFound*) live="" ;;
      *)
        cat "$WORK/stderr" >&2
        exit 1
        ;;
    esac
  fi
  if [ ! -f "$desired" ]; then
    if [ -n "$live" ]; then
      log "Delete egress policy of $atespace/$actor"
      ate delete egress-policy "$actor" -a "$atespace"
    fi
    return 0
  fi
  if [ -z "$live" ]; then
    log "Create egress policy of $atespace/$actor"
    create egress-policy "$actor" -a "$atespace" -f "$desired"
    return 0
  fi
  if [ "$(jq -S -c '.rules // []' <<<"$live")" = "$(jq -S -c '.rules // []' "$desired")" ]; then
    return 0
  fi
  log "Update egress policy of $atespace/$actor"
  # An update must carry the uid and the version of the stored policy.
  jq --argjson live "$(jq -c '.metadata | {uid, version}' <<<"$live")" '.metadata += $live' "$desired" >"$WORK/egress-update.json"
  ate update egress-policy "$actor" -a "$atespace" -f "$WORK/egress-update.json"
}

# Deletes an object. NotFound counts as success, so a repeat is safe. Right after an actor moves
# away, the server can still be busy with the object and answers Aborted, so retry for a short time.
# It returns 3 when the server answers FailedPrecondition, and the caller decides what that means.
delete_object() {
  local out tries=0
  until out=$(ate delete "$@" 2>&1); do
    case "$out" in
      *NotFound*) return 0 ;;
      *FailedPrecondition*)
        log "The server refused the delete of $*: $out"
        return 3
        ;;
      *Aborted*) ;;
      *)
        printf '%s\n' "$out" >&2
        exit 1
        ;;
    esac
    tries=$((tries + 1))
    if [ "$tries" -ge 20 ]; then
      printf '%s\n' "$out" >&2
      exit 1
    fi
    sleep "$POLL_SECONDS"
  done
}

delete_template() {
  delete_object actor-template "$1" -a "$2" || exit 1
}

# Deletes the older templates of this actor. Their names are the actor name,
# cut to the length that the chart uses, and 10 hex characters. The optional fourth
# argument lists, one per line, the templates to keep because an actor still uses them.
delete_old_templates() {
  local actor="$1" atespace="$2" keep="$3" in_use="${4:-}" prefix name
  prefix="${actor:0:52}"
  prefix="${prefix%-}"
  fetch get actor-templates -a "$atespace" || return 0
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if grep -qxF -- "$name" <<<"$in_use"; then
      log "Keep old template $atespace/$name: an actor still uses it"
      continue
    fi
    log "Delete old template $atespace/$name"
    delete_template "$name" "$atespace"
  done < <(jq -r --arg pattern "^${prefix}-[0-9a-f]{10}\$" --arg keep "$keep" \
    '.actorTemplates[]? | .metadata.name | select(test($pattern) and . != $keep)' <<<"$FETCHED")
}

# The templates that the actors of an atespace use, one per line. The server runs a golden actor for each template to
# build its golden snapshot. It lives in the atespace of the template, and its name is the uid of the template. It is
# not a user of the template, and DeleteActorTemplate removes it. The Job ignores an actor only when its name is the
# uid of the template that it references. Missing data keeps the reference: a template with no uid ignores nothing.
# Both lists go to jq through files in the work directory: a list can be larger than one argument of the command line.
# A list that is missing, cannot be written or read, is not valid JSON or is not one object fails the function, so the
# caller stops before it deletes a template. The caller must assign the result with a plain assignment.
templates_in_use() {
  fetch get actors -a "$1" || return 0
  printf '%s' "$FETCHED" >"$WORK/actors.json" || return 1
  fetch get actor-templates -a "$1" || return 0
  printf '%s' "$FETCHED" >"$WORK/templates.json" || return 1
  jq -nr --slurpfile actors "$WORK/actors.json" --slurpfile templates "$WORK/templates.json" '
    def one(what): if length == 1 and (.[0] | type) == "object" then .[0] else error(what + " is not one JSON object") end;
    ($actors | one("the actor list")) as $actorList
    | ($templates | one("the template list")) as $templateList
    | ([$templateList.actorTemplates[]? | select((.metadata.uid // "") != "") | {key: .metadata.name, value: .metadata.uid}] | from_entries) as $uid
    | $actorList.actors[]? | . as $actor | $uid[$actor.actorTemplate.name // ""] as $golden
    | select($golden == null or $actor.metadata.name != $golden)
    | $actor.actorTemplate.name // empty'
}

# The server builds the golden snapshot of a new template: it starts a golden actor, takes a
# snapshot and tags it. An actor created from the template starts from that snapshot. The status
# names the tag when the snapshot is ready, and holds an error message when the build failed for good.
# It returns 0 when the build ended, and sets GOLDEN_ERROR to the error of a failed build.
golden_snapshot_done() {
  local atespace="$1" template="$2"
  GOLDEN_ERROR=""
  fetch get actor-template "$template" -a "$atespace" || return 1
  GOLDEN_ERROR=$(jq -r '.status.goldenSnapshotStatus.errorMessage // ""' <<<"$FETCHED")
  [ -n "$GOLDEN_ERROR" ] || [ -n "$(jq -r '.status.goldenSnapshotStatus.goldenTag.name // ""' <<<"$FETCHED")" ]
}

# Registers the template of a template-only entry. Another client creates actors from it, and an
# actor keeps the template it started from. So an older template is deleted only when no actor uses it.
reconcile_template_only() {
  local actor="$1" atespace="$2" template="$3" mode="$4" in_use
  ensure_template "$actor" "$atespace" "$template"
  if [ "$mode" = "template" ]; then
    wait_until "golden snapshot of template $atespace/$template" golden_snapshot_done "$atespace" "$template"
  fi
  if [ -n "$GOLDEN_ERROR" ]; then
    log "FAILED: the golden snapshot of $atespace/$template failed: $GOLDEN_ERROR. The next run makes the template again."
    exit 1
  fi
  # A plain assignment, so a failed list stops the script instead of reading as "no actor".
  in_use=$(templates_in_use "$atespace")
  delete_old_templates "$actor" "$atespace" "$template" "$in_use"
  log "Template $atespace/$template is current"
}

create_actor() {
  local actor="$1" atespace="$2" template="$3"
  ensure_template "$actor" "$atespace" "$template"
  log "Create actor $atespace/$actor from $template"
  create actor "$actor" --template "$template" -a "$atespace"
}

# Moves a suspended actor to the new template. A suspended actor keeps its identity and
# its durable volumes with an update. Its memory and root filesystem restart from the
# new template (measured on kind: the counters of the demo actor restart at 1). The server
# refuses the update when the snapshot location or the volumes differ. Then it returns 1 and
# the actor stays as it is: a sync never deletes an actor. It returns 2 when the server answers Aborted,
# which means that another operation holds the lease of the actor. The caller reads the actor again.
move_actor() {
  local actor="$1" atespace="$2" template="$3" out
  if out=$(ate update actor "$actor" --template "$template" -a "$atespace" 2>&1); then
    log "Moved actor $atespace/$actor to $template in place"
    return 0
  fi
  case "$out" in
    *FailedPrecondition*)
      log "The server refused the in-place update of $atespace/$actor: $out"
      return 1
      ;;
    *Aborted*)
      log "The server is busy with $atespace/$actor: $out"
      return 2
      ;;
    *)
      printf '%s\n' "$out" >&2
      exit 1
      ;;
  esac
}

# Keeps the latest durable snapshot, if any. The revert is idempotent on the server, and it also accepts an actor
# in REVERTING: each step keys on a stored field, so a call finishes a request that an earlier run did not. It returns 1
# on FailedPrecondition and 2 on Aborted when another operation holds the lease of the actor.
revert_actor() {
  local actor="$1" atespace="$2" out
  if out=$(ate revert actor "$actor" -a "$atespace" 2>&1); then
    log "Reverted actor $atespace/$actor. Only the latest durable snapshot, if any, is retained."
    return 0
  fi
  case "$out" in
    *FailedPrecondition*)
      log "The server refused to revert $atespace/$actor: $out"
      return 1
      ;;
    *Aborted*)
      log "The server is busy with $atespace/$actor: $out"
      return 2
      ;;
    *)
      printf '%s\n' "$out" >&2
      exit 1
      ;;
  esac
}

# Records an actor that the sync left as it was, and why. The Job fails at the end with the list.
hold_actor() {
  local actor="$1" atespace="$2" reason="$3" action="$4"
  log "Actor $atespace/$actor is left as it is: $reason"
  HELD+=("$atespace/$actor: $reason $action")
}

actor_gone() {
  if fetch get actor "$1" -a "$2"; then
    LAST_ERROR="the actor is still deleting"
    return 1
  fi
}

# Resumes a suspended actor, so that its first request does not wait for a start. A webhook sender
# gives up after about 10 seconds, and the first start of an actor can take longer than that.
warm_actor() {
  local actor="$1" atespace="$2"
  fetch get actor "$actor" -a "$atespace"
  if [ "$(jq -r '.status.state // ""' <<<"$FETCHED")" = "ACTOR_STATE_SUSPENDED" ]; then
    log "Resume warm actor $atespace/$actor"
    ate resume actor "$actor" -a "$atespace"
  fi
}

# Brings one actor to the template of the plan, or records why it did not. It sets SETTLED to 1 when the actor
# uses the template, and to 0 when the actor is busy or held. It reads the actor again after each change of
# state and after each refusal, up to 5 times, so it does not act on a read that an earlier step made old. A race stays
# between the last read and the call: the revert of this release has no precondition flag in kubectl ate, and the
# server accepts it from RUNNING. If another client resumes a crashed actor between the read and the revert, the revert
# discards that execution. The API has a version guard that the client does not expose. See the README.
# It never returns a failure: the caller goes on with the other actors, and the Job fails at the end.
reconcile_actor() {
  local actor="$1" atespace="$2" template="$3" current state attempt diagnose status now
  diagnose="Verify it with kubectl ate get actor $actor -a $atespace -o json."
  SETTLED=0
  for attempt in 1 2 3 4 5; do
    if ! fetch get actor "$actor" -a "$atespace"; then
      create_actor "$actor" "$atespace" "$template"
      SETTLED=1
      return 0
    fi
    current=$(jq -r '.actorTemplate.name // ""' <<<"$FETCHED")
    state=$(jq -r '.status.state // ""' <<<"$FETCHED")
    case "$state" in
      ACTOR_STATE_DELETING)
        # An operator or an interrupted unregister started this delete. The sync sends no delete.
        log "Actor $atespace/$actor is deleting. Wait until the delete is done."
        if ! wait_transient "actor $atespace/$actor to finish deleting" actor_gone "$actor" "$atespace"; then
          hold_actor "$actor" "$atespace" "it is still deleting." "The sync sends no delete. $diagnose If the delete was interrupted, run the same delete again by hand, then sync again."
          return 0
        fi
        continue
        ;;
      ACTOR_STATE_CRASHED | ACTOR_STATE_REVERTING)
        # A crash loses the worker of the actor, as a roll of the worker pods does. Nothing else repairs it,
        # because the template can be current. Revert is the repair that upstream gives: the actor keeps its
        # identity, its volumes and its egress policy, and its latest durable snapshot, if any. A request that an
        # earlier run or client left in REVERTING does not finish by waiting: the same call finishes it.
        status=0
        revert_actor "$actor" "$atespace" || status=$?
        if [ "$status" = 2 ]; then
          sleep "$POLL_SECONDS"
          continue
        fi
        if [ "$status" = 0 ]; then continue; fi
        # Refused. Read again: another client can have reverted it, or it can run now.
        if ! fetch get actor "$actor" -a "$atespace"; then continue; fi
        now=$(jq -r '.status.state // ""' <<<"$FETCHED")
        if [ "$now" != ACTOR_STATE_CRASHED ] && [ "$now" != ACTOR_STATE_REVERTING ]; then continue; fi
        if [ "$now" = ACTOR_STATE_REVERTING ]; then
          hold_actor "$actor" "$atespace" "it is still reverting and the server refused to revert it again." "Its state is kept. $diagnose The server message above gives the reason."
        else
          hold_actor "$actor" "$atespace" "it has crashed and the server refused to revert it." "Its state is kept. $diagnose The server message above gives the reason."
        fi
        return 0
        ;;
      ACTOR_STATE_SUSPENDED | ACTOR_STATE_RUNNING | ACTOR_STATE_RESUMING | ACTOR_STATE_SUSPENDING) ;;
      *)
        # Any other state, even with the current template: this release of the Job does not know what it means.
        hold_actor "$actor" "$atespace" "its state is unknown (${state:-none})." "$diagnose Then sync again."
        return 0
        ;;
    esac
    if [ "$current" = "$template" ]; then
      SETTLED=1
      return 0
    fi
    if [ "$state" != ACTOR_STATE_SUSPENDED ]; then
      log "Actor $atespace/$actor is busy ($state) and uses $current."
      BUSY+=("$atespace/$actor")
      return 0
    fi
    # The move is final: the old template goes, and an actor that cannot start from the new one is down. So prove it first.
    ensure_template "$actor" "$atespace" "$template"
    if ! wait_transient "golden snapshot of template $atespace/$template" golden_snapshot_done "$atespace" "$template"; then
      GOLDEN_ERROR="the server did not build its golden snapshot in time"
    fi
    if [ -n "$GOLDEN_ERROR" ]; then
      hold_actor "$actor" "$atespace" "the new template $template does not start: $GOLDEN_ERROR." "The actor keeps working on $current. Correct the values, or sync again to try the same template again."
      return 0
    fi
    log "Move actor $atespace/$actor from $current to $template"
    status=0
    move_actor "$actor" "$atespace" "$template" || status=$?
    if [ "$status" = 0 ]; then
      SETTLED=1
      return 0
    fi
    if [ "$status" = 2 ]; then
      sleep "$POLL_SECONDS"
      continue
    fi
    # Refused. Read again: the actor can have started since the first read. Then it is busy, and the next read says so.
    if ! fetch get actor "$actor" -a "$atespace" || [ "$(jq -r '.status.state // ""' <<<"$FETCHED")" != ACTOR_STATE_SUSPENDED ]; then
      continue
    fi
    hold_actor "$actor" "$atespace" "the server refused the in-place update from $current to $template." "Its state and template are kept. $diagnose The server message above gives the reason. Keep the old template in the values until its owner decides."
    return 0
  done
  hold_actor "$actor" "$atespace" "the server stayed busy or its state kept changing during the run." "$diagnose Then sync again."
}

reconcile() {
  local actor="$1" atespace="$2" template="$3" egress_hash="$4" mode="${5:-cold}" current state in_use
  # Without the ConfigMap there is nothing to register, for example when the values of the actor do not render.
  WAIT_SECONDS="$ACTOR_DATA_WAIT_SECONDS" TIMEOUT_EXIT_CODE="$EXIT_NO_ACTOR_DATA" \
    wait_until "ConfigMap of actor $actor holds $template and $egress_hash" actor_data_current "$actor" "$template" "$egress_hash"
  ensure_atespace "$atespace"
  case "$mode" in
    template*)
      reconcile_template_only "$actor" "$atespace" "$template" "$mode"
      return 0
      ;;
  esac

  reconcile_actor "$actor" "$atespace" "$template"
  [ "$SETTLED" = 1 ] || return 0
  reconcile_egress_policy "$actor" "$atespace"
  # A plain assignment, so a failed list stops the script instead of reading as "no actor".
  in_use=$(templates_in_use "$atespace")
  delete_old_templates "$actor" "$atespace" "$template" "$in_use"
  if [ "$mode" = "warm" ]; then warm_actor "$actor" "$atespace"; fi
  log "Actor $atespace/$actor is current"
}

# Adds a member to the binding of a role in the access policy of an atespace. It removes nobody, and it makes no
# change when the member already has the role. An atespace with no policy answers with an empty result and exit
# code 0. An update must carry the uid and the version of the stored policy, and the server answers Aborted when
# the policy changed after the read. A create that finds a policy (AlreadyExists) and an Aborted update both go
# back to the read, so a write of another client is never lost.
reconcile_binding() {
  local atespace="$1" role="$2" member="$3" live out attempt
  ensure_atespace "$atespace"
  for attempt in 1 2 3 4 5; do
    if ! live=$(ate get access-policy -a "$atespace" -o json 2>"$WORK/stderr"); then
      cat "$WORK/stderr" >&2
      exit 1
    fi
    if [ -z "$live" ]; then
      log "Create access policy of $atespace: $role for $member"
      jq -n --arg role "$role" --arg member "$member" '{bindings: [{role: $role, members: [$member]}]}' >"$WORK/policy.json"
      create access-policy -a "$atespace" -f "$WORK/policy.json"
      continue
    fi
    if jq -e --arg role "$role" --arg member "$member" '[.bindings[]? | select(.role == $role) | .members[]?] | index($member) != null' <<<"$live" >/dev/null; then
      return 0
    fi
    log "Update access policy of $atespace: $role for $member"
    jq --arg role "$role" --arg member "$member" '
      if any(.bindings[]?; .role == $role)
      then .bindings |= map(if .role == $role then .members = ((.members // []) + [$member]) else . end)
      else .bindings = ((.bindings // []) + [{role: $role, members: [$member]}])
      end' <<<"$live" >"$WORK/policy.json"
    if out=$(ate update access-policy -a "$atespace" -f "$WORK/policy.json" 2>&1); then
      log "$out"
      return 0
    fi
    case "$out" in
      *Aborted*) sleep "$POLL_SECONDS" ;;
      *)
        printf '%s\n' "$out" >&2
        exit 1
        ;;
    esac
  done
  log "FAILED: the access policy of $atespace did not take $role for $member after 5 tries."
  exit 1
}

# Sets the owners of an atespace to exactly the given members, one per line. An account that is no longer an owner also
# loses its other roles there. If no old owner stays, the agent moved to another account, and every other binding goes
# too, because the old owner wrote it. The Job of the new owner waits for its role and then writes its own bindings.
reconcile_owners() {
  local atespace="$1" owners live out attempt
  owners=$(jq -Rn -c '[inputs | select(. != "")] | unique' <<<"$2")
  ensure_atespace "$atespace"
  for attempt in 1 2 3 4 5; do
    if ! live=$(ate get access-policy -a "$atespace" -o json 2>"$WORK/stderr"); then
      cat "$WORK/stderr" >&2
      exit 1
    fi
    if [ -z "$live" ]; then
      log "Create access policy of $atespace: owner for $owners"
      jq -n --argjson owners "$owners" '{bindings: [{role: "owner", members: $owners}]}' >"$WORK/policy.json"
      create access-policy -a "$atespace" -f "$WORK/policy.json"
      continue
    fi
    if jq -e --argjson owners "$owners" '[.bindings[]? | select(.role == "owner") | .members[]?] | unique == $owners' <<<"$live" >/dev/null; then
      return 0
    fi
    log "Set the owners of $atespace to $owners. They were: $(jq -c '[.bindings[]? | select(.role == "owner") | .members[]?]' <<<"$live")"
    jq --argjson owners "$owners" '
      [.bindings[]? | select(.role == "owner") | .members[]?] as $old
      | ($old - $owners) as $gone
      | (if $old != [] and $gone == $old then [] else
          [.bindings[]? | select(.role != "owner") | .members = ((.members // []) - $gone) | select(.members != [])] end) as $others
      | .bindings = [{role: "owner", members: $owners}] + $others' <<<"$live" >"$WORK/policy.json"
    if out=$(ate update access-policy -a "$atespace" -f "$WORK/policy.json" 2>&1); then
      log "$out"
      continue
    fi
    case "$out" in
      *Aborted*) sleep "$POLL_SECONDS" ;;
      *)
        printf '%s\n' "$out" >&2
        exit 1
        ;;
    esac
  done
  log "FAILED: the access policy of $atespace did not take the owners $owners after 5 tries."
  exit 1
}

# Prints the namespaces of the listed owners as a JSON array: of one atespace, or of all with no argument.
owner_namespaces() {
  jq -Rnc --arg atespace "${1:-}" '
    [inputs | split(" ") | select(.[1] == "owner" and ($atespace == "" or .[0] == $atespace)) | .[2]
      | capture("^user:system:serviceaccount:(?<namespace>[^:]+):").namespace] | unique' <"$BINDINGS"
}

# Deletes each atespace that the bindings do not list, if it is empty. The server refuses the delete of any other one,
# so no actor is lost. The unregister hook of its agent empties it, and needs its role for that, so the role stays.
# Then it verifies who can reach each atespace that stays, because the owner of an atespace writes its policy:
#   not listed  no member can be in the namespace of a listed instance. That instance would reach the old actors.
#   listed      each member is in the namespace of a listed owner, or the bindings of this release name it.
verify_atespaces() {
  local listed names name foreign
  fetch get atespaces || return 0
  names=$(jq -r '.atespaces[]? | .metadata.name' <<<"$FETCHED")
  listed=$(cut -d' ' -f1 "$BINDINGS")
  while IFS= read -r -u 4 name; do
    [ -n "$name" ] || continue
    if grep -qxF -- "$name" <<<"$listed"; then
      fetch get access-policy -a "$name" || continue
      foreign=$(jq -r --arg atespace "$name" --argjson namespaces "$(owner_namespaces "$name")" --rawfile named "$BINDINGS" '
        .bindings[]? | .role as $role | .members[]?
        | select([capture("^user:system:serviceaccount:(?<namespace>[^:]+):").namespace] - $namespaces != [] or (startswith("user:system:serviceaccount:") | not))
        | select("\($atespace) \($role) \(.)" as $line | $named | split("\n") | index($line) == null)
        | "  \($role): \(.)"' <<<"$FETCHED")
      [ -n "$foreign" ] || continue
      log "FAILED: these accounts have a role in atespace $name, but they are not in the namespace of its instance, and accessBindings of the operator does not name them:"
    else
      log "Atespace $name is not in the list. Delete it, if it is empty."
      if delete_object atespace "$name"; then continue; fi
      fetch get access-policy -a "$name" || continue
      log "Atespace $name stays with its objects. These accounts have a role in it:"
      jq -r '.bindings[]? | .role as $role | .members[]? | "  \($role): \(.)"' <<<"$FETCHED"
      foreign=$(jq -r --argjson namespaces "$(owner_namespaces)" '
        .bindings[]? | .role as $role | .members[]?
        | select([capture("^user:system:serviceaccount:(?<namespace>[^:]+):").namespace] | . != [] and . - $namespaces == [])
        | "  \($role): \(.)"' <<<"$FETCHED")
      [ -n "$foreign" ] || continue
      log "FAILED: atespace $name is not in the list, but these accounts in the namespace of a listed instance have a role in it:"
    fi
    log "$foreign"
    FAILED=1
  done 4<<<"$names"
}

# The global policy gives a role in every atespace. This Job writes none, so whoever is in it was put there by another
# owner, for example by an agent account that was a bootstrap owner before the operator existed.
verify_global_policy() {
  local granted
  fetch get access-policy --global || return 0
  granted=$(jq -r '.bindings[]? | .role as $role | .members[]? | "  \($role): \(.)"' <<<"$FETCHED")
  [ -n "$granted" ] || return 0
  log "FAILED: the global access policy gives these accounts a role in every atespace, and the operator did not write it:"
  log "$granted"
  FAILED=1
}

# Deletes every actor, template and tag of an atespace, whoever made them. The actors go first, because the server needs
# the template to delete the volumes of an actor. Only for an atespace that no other release uses.
empty_atespace() {
  local atespace="$1" entry names name
  for entry in actor:actors actor-template:actorTemplates tag:tags; do
    fetch get "${entry%:*}s" -a "$atespace" || continue
    # A plain assignment, so a list that jq cannot read stops the script.
    names=$(jq -r --arg key "${entry#*:}" '.[$key][]? | .metadata.name' <<<"$FETCHED")
    while IFS= read -r -u 4 name; do
      [ -n "$name" ] || continue
      log "Delete ${entry%:*} $atespace/$name"
      DELETED=$((DELETED + 1))
      delete_object "${entry%:*}" "$name" -a "$atespace" || exit 1
    done 4<<<"$names"
  done
}

# Removes what the plan registered: each actor, then its templates. A template that another actor uses stays.
# A template-only entry has no actor of its own, so the hook deletes only its templates.
# With EXCLUSIVE_ATESPACES it empties each atespace, so the actors that a client created at run time go too.
# It runs as the PreDelete hook, only when unregister.enabled is true. It keeps the atespace and its access policy, so
# the account keeps its role, and a repeat finds nothing and succeeds. The operator deletes an empty atespace.
# Each step accepts NotFound. Any other error fails the hook, and Argo CD keeps the Application.
unregister() {
  local actor atespace mode atespaces=" " in_use
  while read -r -u 3 actor atespace _ _ mode; do
    [ -n "$actor" ] || continue
    case "$atespaces" in *" $atespace "*) ;; *)
      wait_until "ate-api-server answers for atespace $atespace" read_atespace "$atespace"
      atespaces="$atespaces$atespace "
      ;;
    esac
    [ "$EXCLUSIVE_ATESPACES" != true ] || continue
    if [[ "$mode" != template* ]]; then
      log "Delete actor $atespace/$actor"
      delete_object actor "$actor" -a "$atespace" || exit 1
    fi
    # A fresh list after the delete, as a plain assignment: a failed list stops the hook.
    in_use=$(templates_in_use "$atespace")
    delete_old_templates "$actor" "$atespace" "" "$in_use"
  done 3<"$PLAN"
  if [ "$EXCLUSIVE_ATESPACES" = true ]; then
    for atespace in $atespaces; do
      empty_atespace "$atespace"
      # The second pass proves it. A client can create an actor after the first list.
      DELETED=0
      empty_atespace "$atespace"
      if [ "$DELETED" -gt 0 ]; then
        log "FAILED: a client still creates objects in atespace $atespace. The next try deletes them."
        exit 1
      fi
    done
  fi
  log "Unregistration done."
}

if [ "${1:-}" = unregister ]; then
  unregister
  exit 0
fi

while read -r -u 3 actor atespace template egress_hash mode; do
  [ -n "$actor" ] || continue
  reconcile "$actor" "$atespace" "$template" "$egress_hash" "${mode:-cold}"
done 3<"$PLAN"

# The bindings come before the busy check, so a busy actor does not hold back a grant.
if [ "$OPERATOR" = true ]; then
  # A plain assignment, so a list that cannot be read stops the script.
  owned=$(awk '$2 == "owner" {print $1}' "$BINDINGS" | sort -u)
  while IFS= read -r -u 4 atespace; do
    [ -n "$atespace" ] || continue
    reconcile_owners "$atespace" "$(awk -v atespace="$atespace" '$1 == atespace && $2 == "owner" {print $3}' "$BINDINGS")"
  done 4<<<"$owned"
fi
if [ -s "$BINDINGS" ]; then
  while read -r -u 3 atespace role member; do
    [ -n "$atespace" ] || continue
    [ "$OPERATOR$role" != trueowner ] || continue
    reconcile_binding "$atespace" "$role" "$member"
  done 3<"$BINDINGS"
fi

if [ "$OPERATOR" = true ]; then
  verify_atespaces
  verify_global_policy
fi

# A busy or held actor keeps its old template and its state. The Job fails so the drift is visible in Argo CD.
# A retry or a later sync moves a busy actor once it is suspended.
if [ "${#BUSY[@]}" -gt 0 ]; then
  log "FAILED: busy actors were not moved to their new template: ${BUSY[*]}. Suspend them, or wait until they suspend, and sync again."
fi
if [ "${#HELD[@]}" -gt 0 ]; then
  log "FAILED: the sync left these actors as they are:"
  printf '  %s\n' "${HELD[@]}"
fi
if [ "$FAILED" = 1 ]; then
  log "Remove these roles, or name the accounts in accessBindings, and sync again. The README of kube-agent-substrate gives the commands: Correct an access policy."
fi
if [ "$FAILED" = 1 ] || [ "${#BUSY[@]}" -gt 0 ] || [ "${#HELD[@]}" -gt 0 ]; then
  exit 1
fi
log "Registration done."
