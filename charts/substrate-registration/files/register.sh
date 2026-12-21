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
# name, egress hash and the mode: warm, cold or template. /actors/<name>/ holds template-name,
# egress-hash, template.yaml and, if the actor has egress rules, egress-policy.json.
# The template name carries a hash of the template. A different name on a live
# actor means the actor must move to a new template. The egress policy has no
# name hash: the script compares it with the live policy and updates it in place.
# A template-only entry (mode "template") registers its template and waits for the golden
# snapshot. It creates no actor and no egress policy: another client creates the actors.
#
# A sync never deletes an actor, and it never deletes a template that an actor uses. The state of an
# actor decides what a sync does when the template of the plan differs from the template of the actor:
#   missing    create the actor.
#   suspended  move it in place. If the server refuses, hold it: the actor keeps its template and state.
#   crashed    revert it to its last snapshot, then act as for suspended. If the server refuses, hold it.
#   deleting   wait, with a limit, until the delete is done, then create the actor. A sync sends no delete.
#   unknown    hold it (no state, or ACTOR_STATE_UNSPECIFIED).
#   other      busy (for example running): leave it. A later sync moves it once it is suspended.
# A held or busy actor stays as it is, with its egress policy and its templates, and the Job fails
# with the reason and the command that an operator can run. Only "unregister" deletes actors, and
# only those of its own plan. Every step reads the live state first and a retry is safe.
set -euo pipefail

NS="${SUBSTRATE_NAMESPACE:-ate-system}"
ACTORS_DIR="${ACTORS_DIR:-/actors}"
PLAN="${PLAN:-/scripts/plan}"
BINDINGS="${BINDINGS:-/scripts/bindings}"
TOKEN_FILE="${TOKEN_FILE:-/var/run/ate/token}"
WAIT_SECONDS="${WAIT_SECONDS:-900}"
POLL_SECONDS="${POLL_SECONDS:-5}"
WORK="$(mktemp -d)"
export ATE_NAMESPACE="$NS"

BUSY=()
HELD=()
SEEN_ATESPACES=" "
LAST_ERROR=""

log() { printf '%s\n' "$*"; }
# --preview lets the client use the preview features that the server enables. The template
# of the substrate-actor chart names its own snapshot location, which needs the gate
# PerTemplateSnapshotLocation on the server and the client flag.
ate() { kubectl-ate --preview --token-file "$TOKEN_FILE" "$@"; }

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
      exit 1
    fi
    sleep "$POLL_SECONDS"
  done
}

# kubectl ate finds a ready pod of ate-api-server, so a successful read shows the API is up.
api_available() {
  LAST_ERROR=$(ate get atespaces -o json 2>&1 >/dev/null) || return 1
}

# The unregister hook holds the owner role in its own atespaces only, so the global list answers
# PermissionDenied. A read of one of its atespaces shows the API is up: success and NotFound both count.
atespace_readable() {
  LAST_ERROR=$(ate get atespace "$1" -o json 2>&1 >/dev/null) || case "$LAST_ERROR" in
    *NotFound*) LAST_ERROR="" ;;
    *) return 1 ;;
  esac
}

# The ConfigMap of the substrate-actor chart is current when it holds the expected hashes.
actor_data_current() {
  [ "$(cat "$ACTORS_DIR/$1/template-name" 2>/dev/null)" = "$2" ] &&
    [ "$(cat "$ACTORS_DIR/$1/egress-hash" 2>/dev/null)" = "$3" ]
}

ensure_atespace() {
  case "$SEEN_ATESPACES" in *" $1 "*) return 0 ;; esac
  SEEN_ATESPACES="$SEEN_ATESPACES$1 "
  if ! fetch get atespace "$1"; then
    log "Create atespace $1"
    create atespace "$1"
  fi
}

ensure_template() {
  local actor="$1" atespace="$2" template="$3"
  if ! fetch get actor-template "$template" -a "$atespace"; then
    log "Create template $atespace/$template"
    create actor-template -f "$ACTORS_DIR/$actor/template.yaml"
  fi
}

# Brings the egress policy of the actor to the rules in the ConfigMap, in place.
reconcile_egress_policy() {
  local actor="$1" atespace="$2" desired="$ACTORS_DIR/$actor/egress-policy.json" live
  live=$(ate get egress-policy "$actor" -a "$atespace" -o json 2>/dev/null || true)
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

# The templates that the actors of an atespace use, one per line.
templates_in_use() {
  fetch get actors -a "$1" || return 0
  jq -r '.actors[]? | .actorTemplate.name // empty' <<<"$FETCHED"
}

# The server builds the golden snapshot of a new template: it starts a golden actor, takes a
# snapshot and tags it. An actor created from the template starts from that snapshot. The status
# names the tag when the snapshot is ready, and holds an error message when the build failed for good.
golden_snapshot_ready() {
  local atespace="$1" template="$2" error
  fetch get actor-template "$template" -a "$atespace" || return 1
  error=$(jq -r '.status.goldenSnapshotStatus.errorMessage // ""' <<<"$FETCHED")
  if [ -n "$error" ]; then
    log "FAILED: the golden snapshot of $atespace/$template failed: $error. Delete the template with kubectl ate, and sync again."
    exit 1
  fi
  [ -n "$(jq -r '.status.goldenSnapshotStatus.goldenTag.name // ""' <<<"$FETCHED")" ]
}

# Registers the template of a template-only entry. Another client creates actors from it, and an
# actor keeps the template it started from. So an older template is deleted only when no actor uses it.
reconcile_template_only() {
  local actor="$1" atespace="$2" template="$3" in_use
  ensure_template "$actor" "$atespace" "$template"
  wait_until "golden snapshot of template $atespace/$template" golden_snapshot_ready "$atespace" "$template"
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
# the actor stays as it is: a sync never deletes an actor.
move_actor() {
  local actor="$1" atespace="$2" template="$3" out
  ensure_template "$actor" "$atespace" "$template"
  if out=$(ate update actor "$actor" --template "$template" -a "$atespace" 2>&1); then
    log "Moved actor $atespace/$actor to $template in place"
    return 0
  fi
  case "$out" in
    *FailedPrecondition*)
      log "The server refused the in-place update of $atespace/$actor: $out"
      return 1
      ;;
    *)
      printf '%s\n' "$out" >&2
      exit 1
      ;;
  esac
}

# Returns a crashed actor to its last snapshot. It returns 1 when the server refuses with
# FailedPrecondition, for example when the actor has no snapshot. The actor stays as it is.
revert_actor() {
  local actor="$1" atespace="$2" out
  if out=$(ate revert actor "$actor" -a "$atespace" 2>&1); then
    log "Actor $atespace/$actor had crashed. Reverted it to its last snapshot."
    return 0
  fi
  case "$out" in
    *FailedPrecondition*)
      log "The server refused to revert $atespace/$actor: $out"
      return 1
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

reconcile() {
  local actor="$1" atespace="$2" template="$3" egress_hash="$4" mode="${5:-cold}" current state in_use
  wait_until "ConfigMap of actor $actor holds $template and $egress_hash" actor_data_current "$actor" "$template" "$egress_hash"
  ensure_atespace "$atespace"
  if [ "$mode" = "template" ]; then
    reconcile_template_only "$actor" "$atespace" "$template"
    return 0
  fi

  if ! fetch get actor "$actor" -a "$atespace"; then
    create_actor "$actor" "$atespace" "$template"
  else
    current=$(jq -r '.actorTemplate.name // ""' <<<"$FETCHED")
    state=$(jq -r '.status.state // ""' <<<"$FETCHED")
    case "$state" in
      ACTOR_STATE_DELETING)
        # Someone else deleted the actor, or an earlier delete did not finish. The sync sends no delete.
        log "Actor $atespace/$actor is deleting. Wait until the delete is done."
        wait_until "actor $atespace/$actor to finish deleting. The sync sends no delete: verify it with kubectl ate get actor $actor -a $atespace" actor_gone "$actor" "$atespace"
        create_actor "$actor" "$atespace" "$template"
        current="$template"
        ;;
      ACTOR_STATE_CRASHED)
        # A crash loses the worker of the actor, as a roll of the worker pods does. Nothing else repairs it,
        # because the template can be current. Revert is the repair that upstream gives: the actor keeps its
        # identity, its volumes and its egress policy, and returns to its last snapshot.
        if revert_actor "$actor" "$atespace"; then
          state="ACTOR_STATE_SUSPENDED"
        else
          hold_actor "$actor" "$atespace" "it has crashed and the server refused to revert it." \
            "Verify it with kubectl ate get actor $actor -a $atespace. To discard its state and create it again, run kubectl ate delete actor $actor -a $atespace, then sync again."
          return 0
        fi
        ;;
    esac
    if [ "$current" != "$template" ]; then
      case "$state" in
        ACTOR_STATE_SUSPENDED)
          log "Move actor $atespace/$actor from $current to $template"
          if ! move_actor "$actor" "$atespace" "$template"; then
            hold_actor "$actor" "$atespace" "the server refused the in-place update from $current to $template." \
              "Its state and template are kept. To discard its state and create it again, run kubectl ate delete actor $actor -a $atespace, then sync again."
            return 0
          fi
          ;;
        "" | ACTOR_STATE_UNSPECIFIED)
          hold_actor "$actor" "$atespace" "its state is unknown and it uses $current." \
            "Verify it with kubectl ate get actor $actor -a $atespace, then sync again."
          return 0
          ;;
        *)
          log "Actor $atespace/$actor is busy ($state) and uses $current."
          BUSY+=("$atespace/$actor")
          return 0
          ;;
      esac
    fi
  fi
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

# Removes what the plan registered: each actor, its templates, and then each atespace that is empty.
# A template-only entry has no actor of its own, so the hook deletes only its templates.
# It runs as the PreDelete hook, only when unregister.enabled is true. The atespace delete needs the
# owner role, which the Job holds in each atespace (see the bindings). An atespace that another
# agent still uses answers FailedPrecondition, and the script leaves it. Each step accepts NotFound.
unregister() {
  local actor atespace mode atespaces=" " first
  read -r _ first _ <"$PLAN" || true
  if [ -z "$first" ]; then
    log "The plan is empty. Nothing to unregister."
    return 0
  fi
  wait_until "ate-api-server in $NS is not available" atespace_readable "$first"
  while read -r -u 3 actor atespace _ _ mode; do
    [ -n "$actor" ] || continue
    if [ "$mode" != "template" ]; then
      log "Delete actor $atespace/$actor"
      delete_object actor "$actor" -a "$atespace" || exit 1
    fi
    delete_old_templates "$actor" "$atespace" ""
    case "$atespaces" in *" $atespace "*) ;; *) atespaces="$atespaces$atespace " ;; esac
  done 3<"$PLAN"
  for atespace in $atespaces; do
    log "Delete atespace $atespace"
    if delete_object atespace "$atespace"; then :; else
      log "Atespace $atespace is not empty. Another agent uses it, so it stays."
    fi
  done
  log "Unregistration done."
}

if [ "${1:-}" = unregister ]; then
  unregister
  exit 0
fi

wait_until "ate-api-server in $NS is not available" api_available
while read -r -u 3 actor atespace template egress_hash mode; do
  [ -n "$actor" ] || continue
  reconcile "$actor" "$atespace" "$template" "$egress_hash" "${mode:-cold}"
done 3<"$PLAN"

# The bindings come before the busy check, so a busy actor does not hold back a grant.
if [ -s "$BINDINGS" ]; then
  while read -r -u 3 atespace role member; do
    [ -n "$atespace" ] || continue
    reconcile_binding "$atespace" "$role" "$member"
  done 3<"$BINDINGS"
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
if [ "${#BUSY[@]}" -gt 0 ] || [ "${#HELD[@]}" -gt 0 ]; then
  exit 1
fi
log "Registration done."
