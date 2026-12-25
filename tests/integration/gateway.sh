# shellcheck shell=bash
# The steps of make test-integration-gateway. run.sh sources this file after the install, the CA step and the worker
# pool, and uses its functions and variables. It sends requests from a probe actor through the egress gateway that the
# chart installed, to origins that run in this cluster. It patches nothing on the gateway.
#
# The credential is a random synthetic value. It lives in one Secret of this cluster and in a variable of this run.
# A response of the origin holds it, so no response body is printed or written to a file.

token="synthetic-$(openssl rand -hex 24)"
placeholder="Bearer actor-placeholder"
origin_a=origin-a.egress-origins.svc
origin_b=origin-b.egress-origins.svc
origin_untrusted=origin-untrusted.egress-origins.svc
denied=0

step "Deploy the synthetic origins"
kubectl create namespace egress-origins >/dev/null
# origin-a has a certificate of the first test CA, origin-b of the second. No bundle ever holds the third CA.
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=substrate-int-test-ca-3" \
  -keyout "$tmp/ca/key3.pem" -out "$tmp/ca/ca3.pem" >/dev/null 2>&1 || fail "openssl made no test CA"
deploy_origin() {
  local name="$1" ca="$2" host="$1.egress-origins.svc"
  printf 'subjectAltName=DNS:%s,DNS:%s.cluster.local\nextendedKeyUsage=serverAuth\n' "$host" "$host" >"$tmp/ca/$name.ext"
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$name" -keyout "$tmp/ca/$name.key" -out "$tmp/ca/$name.csr" >/dev/null 2>&1 &&
    openssl x509 -req -in "$tmp/ca/$name.csr" -CA "$tmp/ca/ca$ca.pem" -CAkey "$tmp/ca/key$ca.pem" -CAcreateserial \
      -days 2 -extfile "$tmp/ca/$name.ext" -out "$tmp/ca/$name.crt" >/dev/null 2>&1 || fail "openssl made no certificate for $name"
  kubectl -n egress-origins create secret tls "$name-tls" --cert="$tmp/ca/$name.crt" --key="$tmp/ca/$name.key" >/dev/null
  sed -e "s|ORIGIN_NAME|$name|g" -e "s|ORIGIN_IMAGE|$origin_image|g" "$here/gateway/origin.yaml" | kubectl apply -f - >/dev/null
}
deploy_origin origin-a 1
deploy_origin origin-b 2
deploy_origin origin-untrusted 3
origins_ready() { kubectl -n egress-origins wait --for=condition=Available deployment --all --timeout=180s >/dev/null; }
origins_ready

kubectl create namespace egress-secrets >/dev/null
printf '%s' "$token" | kubectl -n egress-secrets create secret generic api-token --from-file=token=/dev/stdin >/dev/null

step "Register the probe actor"
actors_args=(-f "$here/gateway/actors-values.yaml" --set "actors[0].image=$probe_image")
install_actor || fail "the substrate-actor chart did not install"
install_operator
install_registration || { registration_job_log | tail -30; fail "the registration Job failed"; }
refresh_token
probe_state() { ate get actor egress-probe -a egress -o json | jq -r '.status.state // ""'; }
probe_settled() { case "$(probe_state)" in ACTOR_STATE_SUSPENDED | ACTOR_STATE_RUNNING) return 0 ;; *) return 1 ;; esac; }
probe_running() { [ "$(probe_state)" = ACTOR_STATE_RUNNING ]; }
wait_for 300 "the probe actor settles" probe_settled
probe_running || ate resume actor egress-probe -a egress >"$logs/resume-probe.log" 2>&1 || { cat "$logs/resume-probe.log"; fail "kubectl ate resume failed"; }
wait_for 300 "the probe actor is RUNNING" probe_running
start_proxy egress-probe egress /healthz

# One request of the actor to https://$1/echoheaders. A second argument is the value of the Authorization header.
# The answer is the JSON of the probe. It can hold the credential.
probe_fetch() {
  local args=(--data-urlencode "url=https://$1/echoheaders" --data-urlencode roots=system)
  [ -z "${2:-}" ] || args+=(--data-urlencode "header=Authorization:$2")
  curl -sS -m 40 -G "${args[@]}" "http://127.0.0.1:$proxy_port/fetch"
}
answer=
# A pipe and not a here-string: bash can write a here-string to a temporary file.
answer_jq() { printf '%s' "$answer" | jq "$@"; }
# Status of the last fetch, and its transport error if it had one. Never the body.
last_status() { answer_jq -r '"status=\(.status // "none") tls=\(.tls_handshake // "none") error=\(.error // "none")"' 2>/dev/null || echo "no JSON"; }
fetch_status() {
  answer="$(probe_fetch "$1" "${3:-}")" || return 1
  [ "$(answer_jq -r '.status // ""')" = "$2" ]
}
# The origin got the injected credential and not the value of the actor.
fetch_injected() {
  answer="$(probe_fetch "$origin_a" "$placeholder")" || return 1
  EXPECTED="Bearer $token" answer_jq -e '.status == "200" and ((.body | fromjson).headers.Authorization == env.EXPECTED)' >/dev/null 2>&1
}
expect() {
  local seconds="$1" what="$2"
  shift 2
  local deadline=$((SECONDS + seconds))
  until "$@"; do
    [ "$SECONDS" -lt "$deadline" ] || fail "timed out after ${seconds}s: $what. Last answer: $(last_status)"
    sleep 3
  done
}
# Runs the fetch in "$@" after the status page shows the policy. A transport error or a 503 returns 1, so the
# caller retries. Any other result than the wanted one is wrong enforcement and stops the run.
enforced() {
  "$@" && return 0
  case "$(answer_jq -r '.status // ""' 2>/dev/null)" in "" | 503) return 1 ;; esac
  fail "wrong enforcement by the gateway: $(last_status)"
}
# Set by apply_policy. Empty before the first change of the policy.
policy_changed_at=
since_policy() { [ -z "$policy_changed_at" ] || echo ", $((SECONDS - policy_changed_at)) seconds after the policy change"; }
expect_denied() {
  expect 300 "$1: the gateway denies the credential request with 403" enforced fetch_status "$origin_a" 403 "$placeholder"
  [[ "$answer" != *"$token"* ]] || fail "$1: the denied answer holds the credential"
  denied=$((denied + 1))
  log "$1: denied with 403$(since_policy)"
}
expect_allowed() {
  expect 300 "$1: the origin receives the injected credential" enforced fetch_injected
  log "$1: the origin received the injected credential in place of the value of the actor$(since_policy)"
}

step "Verify credential injection: deny before the grant, allow, revoke and malformed policy, on one provider pod"
# The route works before any grant: a request without the header needs no credential.
expect 300 "a request without the header reaches origin-a" fetch_status "$origin_a" 200
answer_jq -e '(.body | fromjson).headers | has("Authorization") | not' >/dev/null || fail "the gateway added a header that the actor did not send"
watch_provider egress egress-secrets
grant=$'policies:\n- atespace: egress\n  allowedNamespaces: [egress-secrets]\n'
revoke=$'policies: []\n'
malformed=$'policies:\n- atespace: egress\n  allowedNamespace: [egress-secrets]\n'
# Sets the policy, waits until the provider shows it, and logs the time.
apply_policy() {
  local what="$1" policy="$2" granted="$3" error="$4"
  policy_changed_at=$SECONDS
  set_policy "$policy"
  wait_for 300 "the provider shows $what" policy_is "$granted" "$error"
  log "$what: on the status page after $((SECONDS - policy_changed_at)) seconds"
  provider_unchanged || fail "the provider pod $provider changed during: $what"
}
policy_is false false || fail "the provider starts with another policy than the empty one: $(policy_state)"
expect_denied "before the grant"
apply_policy "the grant" "$grant" true false
expect_allowed "after the grant"
apply_policy "a malformed file after the grant" "$malformed" true true
expect_allowed "with a malformed file, the last good grant stays"
apply_policy "the revoke that recovers from the malformed file" "$revoke" false false
expect_denied "after the revoke"
apply_policy "a malformed file after the revoke" "$malformed" false true
expect_denied "with a malformed file, the last good revoke stays"
apply_policy "the grant that recovers from the malformed file" "$grant" true false
expect_allowed "after the recovery"
apply_policy "the last revoke" "$revoke" false false
expect_denied "after the last revoke"
provider_unchanged || fail "the provider pod $provider changed"
log "provider pod $provider ($provider_uid) did not restart. Denied requests verified: $denied"

step "Verify the trust of the gateway: untrusted issuer, rotation and a mixed bundle"
gateway_log_has_refusal() {
  kubectl -n ate-system logs "pod/$gateway" -c envoy --since-time="$2" | grep -F "$1" | grep CERTIFICATE_VERIFY_FAILED >/dev/null
}
# A 503 can have another cause, so one try needs both the status and the log line.
certificate_refused() {
  if fetch_status "$1" 503; then
    gateway_log_has_refusal "$1" "$2"
    return
  fi
  [ -z "$(answer_jq -r '.status // ""' 2>/dev/null)" ] || fail "unexpected response from untrusted $1: $(last_status)"
  return 1
}
# The gateway refuses the certificate of the origin, and its log gives that reason.
expect_untrusted() {
  local host="$1" since
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  expect 120 "the gateway refuses the certificate of $host with 503 and logs a certificate error" certificate_refused "$host" "$since"
  log "$host: refused with 503 and CERTIFICATE_VERIFY_FAILED"
}
# Replaces the bundle, waits for the file in the gateway, then restarts the origins. Without the restart the gateway
# could answer on a connection that it opened under the old bundle.
use_bundle() {
  local changed_at=$SECONDS
  # replace, not apply: the public roots are larger than the limit of the last-applied annotation.
  kubectl -n ate-system create configmap egress-roots --from-file=ca.crt="$1" --dry-run=client -o yaml | kubectl replace -f - >/dev/null
  wait_for 300 "the file in $gateway holds $(basename "$1")" gateway_roots_are "$1"
  log "$(basename "$1") reached $gateway after $((SECONDS - changed_at)) seconds"
  kubectl -n egress-origins delete pod --all --wait >/dev/null
  origins_ready
}
# The bundle is the first CA here.
expect 120 "origin-a is trusted" fetch_status "$origin_a" 200
log "$origin_a: trusted by the first CA"
expect_untrusted "$origin_b"

use_bundle "$tmp/ca/ca2.pem"
# This success shows that the gateway loaded the new bundle. So the refusal after it comes from that bundle.
expect 300 "origin-b is trusted after the rotation" fetch_status "$origin_b" 200
log "$origin_b: trusted after the rotation to the second CA"
expect_untrusted "$origin_a"

# The public roots of the gateway image plus both test CAs.
kubectl -n ate-system exec "pod/$gateway" -c envoy -- cat /etc/ssl/certs/ca-certificates.crt >"$tmp/ca/public.pem"
[ "$(grep -c 'BEGIN CERTIFICATE' "$tmp/ca/public.pem")" -gt 10 ] || fail "the gateway image gave no public roots"
cat "$tmp/ca/public.pem" "$tmp/ca/ca1.pem" "$tmp/ca/ca2.pem" >"$tmp/ca/mixed.pem"
use_bundle "$tmp/ca/mixed.pem"
expect 300 "origin-a is trusted by the mixed bundle" fetch_status "$origin_a" 200
expect 120 "origin-b is trusted by the mixed bundle" fetch_status "$origin_b" 200
log "the mixed bundle trusts both test origins"
expect_untrusted "$origin_untrusted"
gateway_unchanged || fail "the gateway pod $gateway changed during the trust steps"
log "gateway pod $gateway ($gateway_uid) did not restart"

step "Verify the actor token: signature, claims, and no token without the header"
expect 120 "a request without the header reaches origin-b" fetch_status "$origin_b" 200
answer_jq -e '(.body | fromjson).headers | has("Authorization") | not' >/dev/null || fail "the gateway added a token that the actor did not ask for"
expect 120 "origin-b answers a request with the header" enforced fetch_status "$origin_b" 200 "$placeholder"
base64url_decode() {
  local value="${1//-/+}"
  value="${value//_//}"
  while [ $((${#value} % 4)) -ne 0 ]; do value+="="; done
  printf '%s' "$value" | openssl base64 -d -A
}
authorization="$(answer_jq -r '(.body | fromjson).headers.Authorization')"
[ "$authorization" != "$placeholder" ] || fail "origin-b received the value of the actor"
[[ "$authorization" =~ ^Bearer\ [A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$ ]] || fail "origin-b received no JWT after the prefix"
actor_token="${authorization#Bearer }"
jwt_signature="${actor_token##*.}"
jwt_signed="${actor_token%.*}"
jwt_payload="${jwt_signed#*.}"
jwt_header="$(base64url_decode "${jwt_signed%%.*}")"

issuer_document() { kubectl get --raw "/api/v1/namespaces/ate-system/services/https:idp:443/proxy$1"; }
base64url_hex() { base64url_decode "$1" | od -An -v -tx1 | tr -d ' \n'; }
# openssl reads neither a JWK nor the raw signature of a JWT, so both become DER first.
to_der() { openssl asn1parse -genconf /dev/stdin -noout -out "$1"; }
signature_verifies() { printf '%s' "$1" | openssl dgst -sha256 -verify "$tmp/jwt-key.pem" -signature "$tmp/jwt-signature.der" >/dev/null 2>&1; }

issuer="$(issuer_document /.well-known/openid-configuration | jq -r .issuer)" || fail "no discovery document"
key="$(issuer_document /openid/v1/jwks | jq -c --argjson header "$jwt_header" '.keys[] | select(.kid == $header.kid and .alg == "ES256" and $header.alg == "ES256")')"
[ -n "$key" ] || fail "the issuer publishes no ES256 key for the token"
to_der "$tmp/jwt-key.der" <<EOF
asn1=SEQUENCE:key
[key]
algorithm=SEQUENCE:algorithm
point=FORMAT:HEX,BITSTRING:04$(base64url_hex "$(jq -r .x <<<"$key")")$(base64url_hex "$(jq -r .y <<<"$key")")
[algorithm]
type=OID:id-ecPublicKey
curve=OID:prime256v1
EOF
openssl pkey -pubin -inform DER -in "$tmp/jwt-key.der" -out "$tmp/jwt-key.pem"
signature_hex="$(base64url_hex "$jwt_signature")"
to_der "$tmp/jwt-signature.der" <<EOF
asn1=SEQUENCE:signature
[signature]
r=INTEGER:0x${signature_hex:0:64}
s=INTEGER:0x${signature_hex:64}
EOF
signature_verifies "$jwt_signed" || fail "the signature of the token does not verify against the issuer"
! signature_verifies "${jwt_signed}x" || fail "the signature check accepts a changed token"
base64url_decode "$jwt_payload" | jq -e --arg iss "$issuer" --arg aud "https://$origin_b" '
  .iss == $iss and .sub == "actor/egress/egress-probe" and .aud == [$aud] and .exp - .iat == 300 and (.nbf | type) == "number" and .nbf <= now and .exp > now
' >/dev/null || fail "the token has other claims than the policy asks for"
log "$origin_b received a token of $issuer for actor/egress/egress-probe that verifies, in place of the value of the actor"

step "Verify that no log holds the credential"
# The logs stay in a variable and the match is a shell builtin: no file and no command argument holds the credential.
scan_log() {
  local content
  content="$(kubectl -n "$1" logs "$2" --all-containers --tail=-1 2>&1)" || fail "no logs of $2"
  kubectl -n "$1" get "$2" -o json | jq -e '
    .status.containerStatuses | length > 0 and all(.[]; .restartCount == 0)
  ' >/dev/null || fail "cannot verify complete logs for $2 after a restart or missing status"
  [[ "$content" != *"$token"* ]] || fail "a log of $2 holds the credential"
  [[ "$content" != *"$actor_token"* ]] || fail "a log of $2 holds the actor token"
}
scan_pods() {
  local namespace="$1" pods pod
  shift
  pods="$(kubectl -n "$namespace" get pods "$@" -o name)"
  [ -n "$pods" ] || fail "no pod in $namespace ($*), so no log was read"
  for pod in $pods; do scan_log "$namespace" "$pod"; done
}
for app in atenet-egress k8s-credential-provider atenet-router atelet; do
  scan_pods ate-system -l "app=$app"
done
scan_pods harness-workers
log "no log of the gateway, the provider, the router, atelet or the workers holds the credential or the actor token"
