# Every check lives here. The CI workflow only sets up the environment and
# calls a target, so a run on a laptop matches a run on GitHub.
#
# Run inside the kube-devenv image. Values arrive as Make variables:
#   BASE_REF  commit the branch started from; empty skips commit-messages
#   IMAGE     name of the install image, for image and test-image
#   REGISTRATION_IMAGE  name of the registration image, for image-registration and test-image-registration
#   PLATFORM  target platform of image, such as linux/arm64; empty builds for this host
#
# image, test-image and test-integration need Docker. test-integration also needs kubectl, helm, jq, curl and openssl. Run them on the host, not in the devenv image.
# CI runs test-commit, test-image, test-image-registration, verify-release-upstream and test-integration.
# Manual only, never in CI: test-integration-gateway, test-integration-roles, test-integration-policy-reload and test-upstream-provider-reload.

SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c

CHECKS   ?= /usr/share/kube-devenv/checks
BASE_REF ?= $(shell git rev-parse --verify --quiet origin/main)
IMAGE    ?= substrate-install:local
REGISTRATION_IMAGE ?= substrate-registration:local
PLATFORM ?=
export REQUIRE_SIGNOFF := 0

.PHONY: test-examples test-commit test-fast hooks lint-yaml lint-pipelines lint-renovate charts test-charts test-register test-contract test-template-fields test-release-pins test-install-hash test-ready-pod test-policy-status test-integration-overlay test-integration-isolation test-upstream-provider-reload test-integration-policy-reload test-integration-gateway test-integration-roles verify-release-upstream secrets commit-messages image test-image publish image-registration test-image-registration publish-registration test-integration

test-commit: test-fast lint-yaml lint-pipelines lint-renovate charts test-charts test-register test-contract test-template-fields test-release-pins test-install-hash test-ready-pod test-policy-status test-integration-overlay test-integration-isolation test-examples commit-messages

test-fast: secrets

hooks:
	git config core.hooksPath .githooks

lint-yaml:
	yamllint -d '{extends: relaxed, rules: {line-length: disable}}' charts/*/Chart.yaml charts/*/values.yaml charts/*/ci .github/workflows

lint-pipelines:
	$(CHECKS)/pipeline-lint.sh .

lint-renovate:
	python3 -c "import json; json.load(open('renovate.json'))"

# A quick lint, not proof of an install. It lints and renders each chart with every
# ci/*values.yaml file (one per profile and actor count), then validates the output
# against the Kubernetes and CRD schemas. It cannot show that a cluster accepts the result.
# The ate.dev WorkerPool has no public JSON schema. The kube-devenv script cannot skip one kind (kubeconform env var KUBECONFORM_SKIP has no effect), so it ignores every missing schema. The unit tests assert the WorkerPool shape.
charts:
	python3 -m json.tool charts/substrate-workers/files/dashboard.json >/dev/null
	python3 -m json.tool charts/substrate-workers/files/logs-dashboard.json >/dev/null
	KUBECONFORM_IGNORE_MISSING_SCHEMAS=1 $(CHECKS)/helm-kubeconform.sh .

# What the charts render, as declared tests (helm-unittest).
test-charts:
	helm unittest charts/*

# The registration script against a stub of kubectl-ate: the idle gate and the no-change rerun.
test-register:
	bash charts/substrate-registration/tests/register_test.sh

# One Substrate release in every pin. Each file that names the release must name the one of the install image:
# the tag, the commit, the kubectl-ate URLs, substrate.version, the two appVersion values and the worker image of
# substrate-workers. A pin that stays on the old release fails here. Offline: verify-release-upstream compares the
# pins with the upstream tag, the release files and the worker image in the registry.
test-release-pins:
	set -e; \
	pin() { sed -n "s/$$1//p" "$$2"; }; \
	tag=$$(pin '^ARG SUBSTRATE_TAG=' images/substrate-install/Dockerfile | sort -u); \
	commit=$$(pin '^ARG SUBSTRATE_COMMIT=' images/substrate-install/Dockerfile | sort -u); \
	test -n "$$tag" -a -n "$$commit" -a "$$(echo "$$tag" | wc -l | tr -d ' ')" = 1 -a "$$(echo "$$commit" | wc -l | tr -d ' ')" = 1 || { echo "the install image must pin one tag and one commit: [$$tag] [$$commit]"; exit 1; }; \
	same() { test "$$2" = "$$3" || { echo "stale pin, $$1: $$2, the install image has $$3"; exit 1; }; }; \
	same 'registration image tag' "$$(pin '^ARG SUBSTRATE_TAG=' images/substrate-registration/Dockerfile)" "$$tag"; \
	same 'counter image tag' "$$(pin '^ARG SUBSTRATE_TAG=' tests/integration/counter/Dockerfile)" "$$tag"; \
	same 'counter image commit' "$$(pin '^ARG SUBSTRATE_COMMIT=' tests/integration/counter/Dockerfile)" "$$commit"; \
	same 'substrate.version' "$$(pin '^  version: ' charts/substrate-install/values.yaml)" "$$tag"; \
	same 'install appVersion' "$$(pin '^appVersion: ' charts/substrate-install/Chart.yaml)" "$$tag"; \
	same 'registration appVersion' "$$(pin '^appVersion: ' charts/substrate-registration/Chart.yaml)" "$$tag"; \
	same 'worker image tag' "$$(pin '^  tag: ' charts/substrate-workers/values.yaml)" "$$tag"; \
	for arch in amd64 arm64; do \
	  same "kubectl-ate $$arch URL" "$$(grep -c "/releases/download/$$tag/kubectl-ate-linux-$$arch /kubectl-ate$$" images/substrate-registration/Dockerfile || true)" 1; \
	done; \
	same 'kubectl-ate URLs' "$$(grep -c 'releases/download/v[^/]*/kubectl-ate-' images/substrate-registration/Dockerfile)" 2; \
	grep -Eq '^  digest: sha256:[a-f0-9]{64}$$' charts/substrate-workers/values.yaml || { echo 'the worker image needs a sha256 digest'; exit 1; }; \
	helm template x charts/substrate-workers | grep -Eq "workerImage: ghcr.io/agent-substrate/substrate/ateworker-gvisor:$$tag@sha256:[a-f0-9]{64}$$"; \
	echo "release pins agree on $$tag $$commit"

# The Job and the config map of the install chart are named with a hash of the inputs. The same inputs must give
# the same name, and each effective input must change it. Each file in tests/install-hash is one valid change.
# A render that fails, or a Job and a config map without the same hashed name, fails the target.
# Each file in tests/install-hash/invalid must make helm template fail, with the error that its first line
# names ("# expect: <regex>"). Empty sets of fixtures, a broken file and an error of another kind fail the target.
# The release name stays fixed, because the service account name is an input.
test-install-hash:
	set -e; \
	chart="charts/substrate-install -f charts/substrate-install/ci/aws-values.yaml"; \
	jobname() { \
	  out=$$(helm template x $$chart "$$@" -s templates/job.yaml -s templates/configmap.yaml 2>&1) || { echo "render failed: $$*" >&2; echo "$$out" | tail -3 >&2; return 1; }; \
	  names=$$(printf '%s\n' "$$out" | awk '/^kind:/{k=$$2} /^metadata:/{m=1;next} m&&/^  name:/{print k"="$$2; m=0}'); \
	  job=$$(printf '%s\n' "$$names" | sed -n 's/^Job=//p'); config=$$(printf '%s\n' "$$names" | sed -n 's/^ConfigMap=//p'); \
	  case "$$job" in *-substrate-install-[a-f0-9][a-f0-9][a-f0-9][a-f0-9][a-f0-9][a-f0-9][a-f0-9][a-f0-9][a-f0-9][a-f0-9]) ;; *) echo "no hashed Job name: $$*" >&2; return 1 ;; esac; \
	  test "$$job" = "$$config" || { echo "the Job and the config map have other names: $$job $$config" >&2; return 1; }; \
	  printf '%s\n' "$$job"; \
	}; \
	base=$$(jobname); \
	test "$$base" = "$$(jobname)" || { echo 'the same inputs give another name'; exit 1; }; \
	test "$$base" = "$$(jobname --set substrate.version=$$(sed -n 's/^  version: //p' charts/substrate-install/values.yaml))" || { echo 'an input set to its default changes the name'; exit 1; }; \
	changes=0; \
	for file in tests/install-hash/*.yaml; do \
	  test -f "$$file" || { echo "no fixture of a valid change: $$file"; exit 1; }; \
	  other=$$(jobname -f "$$file") || exit 1; \
	  test "$$base" != "$$other" || { echo "an effective input does not change the name: $$file"; exit 1; }; \
	  changes=$$((changes + 1)); \
	done; \
	refused=0; \
	for file in tests/install-hash/invalid/*.yaml; do \
	  test -f "$$file" || { echo "no fixture of an invalid input: $$file"; exit 1; }; \
	  expect=$$(sed -n 's/^# expect: //p' "$$file"); \
	  test -n "$$expect" || { echo "$$file names no expected error (first line: # expect: <regex>)"; exit 1; }; \
	  if out=$$(helm template x $$chart -f "$$file" 2>&1); then echo "the chart accepts input that it must refuse: $$file"; exit 1; fi; \
	  printf '%s\n' "$$out" | grep -Eq -- "$$expect" || { echo "$$file fails with another error than '$$expect':"; echo "$$out" | head -3; exit 1; }; \
	  refused=$$((refused + 1)); \
	done; \
	echo "install hash is stable, $$changes changes of inputs give another name and $$refused invalid inputs fail with their error"

# The filter that the integration test uses to pick one pod of the egress gateway or the credential provider. Each file ok-* in
# tests/integration/ready-pod must give one pod, with the name that the file holds. Each file fail-* must make the
# filter fail with its message. An empty set of files fails.
test-ready-pod:
	set -e; \
	ok=0; refused=0; \
	for file in tests/integration/ready-pod/ok-*.json; do \
	  test -f "$$file" || { echo "no fixture: $$file"; exit 1; }; \
	  out=$$(jq -ce -f tests/integration/ready-pod.jq "$$file") || { echo "the filter refuses $$file"; exit 1; }; \
	  want=$$(jq -r '.items | map(select(.metadata.deletionTimestamp == null)) | .[0].metadata.name' "$$file"); \
	  test "$$(echo "$$out" | jq -r .name)" = "$$want" || { echo "the filter picks another pod than $$want for $$file: $$out"; exit 1; }; \
	  ok=$$((ok + 1)); \
	done; \
	for file in tests/integration/ready-pod/fail-*.json; do \
	  test -f "$$file" || { echo "no fixture: $$file"; exit 1; }; \
	  if out=$$(jq -ce -f tests/integration/ready-pod.jq "$$file" 2>&1); then echo "the filter accepts $$file: $$out"; exit 1; fi; \
	  echo "$$out" | grep -Eq 'expected one pod|is not running and ready' || { echo "$$file fails with another error: $$out"; exit 1; }; \
	  refused=$$((refused + 1)); \
	done; \
	echo "ready pod filter: $$ok pods picked and $$refused cases refused"

# The filter of the policy reload test reads the /statusz page of the credential provider. Each ok-*.json page in
# tests/integration/policy-status must give the .want output. Each fail-*.json page must make the filter fail, with
# an error that matches the regex in its .expect file. Both sets must be present, so an empty directory or a
# filter that never fails cannot pass.
test-policy-status:
	set -e; \
	run() { jq -c --arg atespace policy-probe --arg namespace policy-probe-ns -f tests/integration/policy-status.jq "$$1"; }; \
	ok=0; refused=0; \
	for file in tests/integration/policy-status/ok-*.json; do \
	  test -f "$$file" || { echo "no ok fixture"; exit 1; }; \
	  got=$$(run "$$file"); \
	  test "$$got" = "$$(cat "$${file%.json}.want")" || { echo "$$file: the filter gives $$got"; exit 1; }; \
	  ok=$$((ok + 1)); \
	done; \
	for file in tests/integration/policy-status/fail-*.json; do \
	  test -f "$$file" || { echo "no fail fixture"; exit 1; }; \
	  test -s "$${file%.json}.expect" || { echo "$$file: no .expect file"; exit 1; }; \
	  if err=$$(run "$$file" 2>&1 >/dev/null); then echo "$$file: the filter accepted the page"; exit 1; fi; \
	  echo "$$err" | grep -Eq -- "$$(cat "$${file%.json}.expect")" || { echo "$$file: wrong error: $$err"; exit 1; }; \
	  refused=$$((refused + 1)); \
	done; \
	echo "policy status filter: $$ok pages read as expected and $$refused pages refused"

# The opt-in provider values must turn the provider on, and the ordinary values must keep it off, so that the
# snapshot test is the same with and without the overlay file.
test-integration-overlay:
	set -e; \
	digest=sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd; \
	doc() { helm template x charts/substrate-install -f tests/integration/install-values.yaml --set image.digest=$$digest "$$@" -s templates/configmap.yaml | grep 'credentialProvider:'; }; \
	doc | grep -q '"enabled":false' || { echo 'the ordinary values no longer turn the provider off'; exit 1; }; \
	! doc | grep -q 'k8s.io' || { echo 'the ordinary values turn the provider on'; exit 1; }; \
	doc -f tests/integration/credential-provider-values.yaml | grep -q '"name":"k8s.io"' || { echo 'the opt-in values do not turn the provider on'; exit 1; }; \
	! doc -f tests/integration/credential-provider-values.yaml | grep -q '"enabled":false' || { echo 'the opt-in values keep the disabled setting'; exit 1; }; \
	echo 'integration values: the provider is off by default and on with the overlay'

# Manual only. CI never runs it. Runs the policy reload tests of the provider in the source of the pinned release,
# with the pinned Go image. They call the authorizer in process: they send no gRPC call. Needs Docker and the network. They exercise the grant, the refusal, a malformed file and a missing file on a
# policy file that is swapped the way the kubelet swaps a ConfigMap volume. Nothing is built into an image.
test-upstream-provider-reload:
	set -e; \
	tag=$$(sed -n 's/^ARG SUBSTRATE_TAG=//p' images/substrate-install/Dockerfile | head -1); \
	commit=$$(sed -n 's/^ARG SUBSTRATE_COMMIT=//p' images/substrate-install/Dockerfile | head -1); \
	go_image=$$(sed -n 's/^ARG GO_IMAGE=//p' tests/integration/counter/Dockerfile); \
	docker run --rm --memory 3g --entrypoint sh "$$go_image" -euc "\
	  git clone --quiet --depth 1 --branch $$tag https://github.com/agent-substrate/substrate /src 2>/dev/null; \
	  test \"\$$(git -C /src rev-parse HEAD)\" = $$commit; \
	  cd /src; \
	  go test -count=1 ./cmd/credential-provider/kubernetes-secrets -run 'TestLoadNamespaceAuthorizerReloads|TestNamespaceAuthorizerPoliciesAreOred' -v > /tmp/out.txt 2>&1 || { cat /tmp/out.txt; exit 1; }; \
	  grep -E '^(--- |ok|PASS)' /tmp/out.txt; \
	  for name in TestLoadNamespaceAuthorizerReloads TestNamespaceAuthorizerPoliciesAreOred; do grep -q -- \"--- PASS: \$$name\" /tmp/out.txt || { echo \"\$$name did not pass or did not run\"; exit 1; }; done"

# Manual only. CI never runs it. It installs with the credential provider and verifies the reload of its policy file
# on one provider pod. After the install and the native CA step it stops, so it skips the worker pool, the actor and
# the snapshot steps. It uses its own cluster name, substrate-int-policy, and refuses to start if that name is in use.
test-integration-policy-reload:
	POLICY_RELOAD=1 bash tests/integration/run.sh

# Manual only. CI never runs it. A probe actor sends requests through the egress gateway that the chart installed,
# to synthetic origins in the cluster: credential injection before a grant, after it and after a revoke, a
# malformed policy, an untrusted issuer, a CA rotation and a mixed bundle. It uses its own cluster name,
# substrate-int-gateway. See tests/integration/gateway.sh.
test-integration-gateway:
	GATEWAY=1 bash tests/integration/run.sh

# Manual only. CI runs the same steps at the end of test-integration, but not the move of an existing install: this
# target first installs with the accounts of the agents as bootstrap owners, and then moves to the operator.
test-integration-roles:
	ROLES=1 bash tests/integration/run.sh

# Reads the upstream state for the pins. Needs the network, gh and docker with buildx. It is not part of
# test-commit. It checks that the tag points at the pinned commit, that both kubectl-ate files have the pinned
# SHA256 and that the worker image tag has the pinned digest.
verify-release-upstream:
	set -e; \
	tag=$$(sed -n 's/^ARG SUBSTRATE_TAG=//p' images/substrate-install/Dockerfile | head -1); \
	commit=$$(sed -n 's/^ARG SUBSTRATE_COMMIT=//p' images/substrate-install/Dockerfile | head -1); \
	got=$$(git ls-remote https://github.com/agent-substrate/substrate "refs/tags/$$tag^{}" | cut -f1); \
	test "$$got" = "$$commit" || { echo "tag $$tag is $$got, pinned $$commit"; exit 1; }; \
	for arch in amd64 arm64; do \
	  want=$$(sed -n "s|.*--checksum=sha256:\([a-f0-9]*\) .*/download/$$tag/kubectl-ate-linux-$$arch /kubectl-ate|\1|p" images/substrate-registration/Dockerfile); \
	  got=$$(gh release view "$$tag" -R agent-substrate/substrate --json assets --jq ".assets[] | select(.name==\"kubectl-ate-linux-$$arch\") | .digest"); \
	  test "sha256:$$want" = "$$got" || { echo "kubectl-ate $$arch: pinned sha256:$$want, release $$got"; exit 1; }; \
	done; \
	digest=$$(sed -n 's/^  digest: //p' charts/substrate-workers/values.yaml); \
	got=$$(docker buildx imagetools inspect "ghcr.io/agent-substrate/substrate/ateworker-gvisor:$$tag" --format '{{.Manifest.Digest}}'); \
	test "$$digest" = "$$got" || { echo "worker image $$tag: pinned $$digest, registry $$got"; exit 1; }; \
	echo "upstream agrees on $$tag $$commit"

# The registration chart must plan the template names and egress hashes that the substrate-actor chart renders, and its
# snapshot storage location must be the one in the template of the actor.
# The template name hashes the fields that make the template, listed in the pick of the helper. A field that is not in
# the list can never change the name. Each field of an actor in the schema must be in the list or be one of the fields
# below that are not part of the template, and the two charts must list the same fields.
test-template-fields:
	set -e; \
	listed() { sed -n 's/.*pick .actor \(.*\) -}}$$/\1/p' "$$1" | tr -d '"' | tr ' ' '\n' | sort; }; \
	test -n "$$(listed charts/substrate-actor/templates/_helpers.tpl)"; \
	test "$$(listed charts/substrate-actor/templates/_helpers.tpl)" = "$$(listed charts/substrate-registration/templates/_helpers.tpl)" || { echo 'the two charts hash different fields'; exit 1; }; \
	fields=$$(jq -r '.definitions.actor.properties|keys[]' charts/substrate-actor/values.schema.json); test -n "$$fields"; \
	for field in $$fields; do \
	  case "$$field" in egress|warm|templateOnly|client) continue ;; esac; \
	  listed charts/substrate-actor/templates/_helpers.tpl | grep -qx "$$field" || { echo "actor field $$field is neither in the template name hash nor in the list of fields that are not part of the template (Makefile)"; exit 1; }; \
	done

test-contract:
	for profile in aws onprem client; do \
	  actor=$$(helm template x charts/substrate-actor -f charts/substrate-actor/ci/$$profile-values.yaml | sed -n 's/^  template-name: //p;s/^  egress-hash: //p' | paste -sd' ' -); \
	  plan=$$(helm template x charts/substrate-registration -f charts/substrate-registration/ci/$$profile-values.yaml | awk '/^  plan: \|/{f=1;next} f&&/^    /{print $$3, $$4;next} {f=0}' | paste -sd' ' -); \
	  test -n "$$actor" && test "$$actor" = "$$plan" || { echo "contract drift in $$profile: actor=[$$actor] plan=[$$plan]"; exit 1; }; \
	  location=$$(sed -n 's/^snapshotStorageLocation: //p' charts/substrate-registration/ci/$$profile-values.yaml); \
	  stored=$$(helm template x charts/substrate-actor -f charts/substrate-actor/ci/$$profile-values.yaml | sed -n 's/^ *storageLocation: //p' | uniq); \
	  test -n "$$location" && test "$$location" = "$$stored" || { echo "contract drift in $$profile: registration location=[$$location] actor template location=[$$stored]"; exit 1; }; \
	done

# The ready-to-use values in examples/onprem must lint, render and pass the schemas of each chart.
# The install chart renders the stub CRD for the GKE PodMonitoring kind with these values. A placeholder digest stands in for the image of the install and registration charts.
test-examples:
	set -e; E=examples/onprem; \
	digest=sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd; \
	for pair in install:install workers:workers actor:actors registration:actors registration:operator; do \
	  chart=$${pair%%:*}; file=$$E/$${pair##*:}-values.yaml; \
	  set --; case $$chart in actor|workers) ;; *) set -- --set image.digest=$$digest;; esac; \
	  helm lint charts/substrate-$$chart -f $$file "$$@" >/dev/null; \
	  helm template x charts/substrate-$$chart -n ate-system -f $$file "$$@" | kubeconform -strict -ignore-missing-schemas -summary >/dev/null; \
	  echo "examples/onprem: $$chart renders with $$file"; \
	done
	helm template x charts/substrate-install -f examples/onprem/install-values.yaml -s templates/configmap.yaml | grep -q 'value: http://rustfs.rustfs.svc:9000$$'
	helm template x charts/substrate-install -f examples/onprem/install-values.yaml -s templates/configmap.yaml | grep -q 'patch-25-atelet-selinux'
	helm template x charts/substrate-install -f examples/onprem/install-values.yaml -s templates/podmonitoring-crd.yaml | grep -q 'name: podmonitorings.monitoring.googleapis.com$$'
	helm template x charts/substrate-workers -f examples/onprem/workers-values.yaml | grep -q 'kind: MutatingAdmissionPolicy$$'

secrets:
	$(CHECKS)/secrets.sh .

commit-messages:
	$(CHECKS)/commit-messages.sh "$(BASE_REF)"

# Builds the install image for the platform of this host. Nothing is pushed.
image:
	docker build $(if $(PLATFORM),--platform $(PLATFORM)) --tag "$(IMAGE)" images/substrate-install

# Runs the steps of the install Job on the real release checkout in the image:
# copy it, add the chart patches in order, then render the control plane. The
# credential provider flags must be present before the patches and gone after.
# It then does the same for the storage patch that the chart generates for each
# ci values file. The backend must appear twice (the plugin sidecar of
# ate-api-server and of atelet), the GCS default must be gone, and the keys must
# appear only with the s3-compatible profile. The detach delay of the onprem values
# must reach the atelet args. It last renders the Postgres sizing
# patch with the default values and with changed values, and applies it to the
# real postgres manifest with the command that the chart gives the Job (read from
# helm template, so a drift fails here): the requests, the limits and the volume
# claim must show the numbers. With no StatefulSet named postgres, it must fail.
# It then applies the OTLP patch to the real ate-otel-config.yaml in the same way, with
# an endpoint and with the export off. If upstream changes the address, it must fail.
# Needs helm and awk on the host.
test-image: image
	IMAGE="$(IMAGE)" bash tests/install-image/test.sh
	IMAGE="$(IMAGE)" bash tests/egress-ca/test-image.sh
	IMAGE="$(IMAGE)" bash tests/otel-provider/test-image.sh

# Pushes the multi-arch install image and prints its digest. CI runs it on main only.
publish:
	docker buildx build --platform linux/amd64,linux/arm64 --push --tag "$(IMAGE)" --metadata-file /tmp/publish-metadata.json images/substrate-install
	@echo "Published $(IMAGE)"
	@echo "Digest: $$(python3 -c "import json; print(json.load(open('/tmp/publish-metadata.json'))['containerimage.digest'])")"

# Builds the registration image for the platform of this host. Nothing is pushed.
image-registration:
	docker build $(if $(PLATFORM),--platform $(PLATFORM)) --tag "$(REGISTRATION_IMAGE)" images/substrate-registration

# Runs the tools of the image: jq parses, curl starts and kubectl-ate reports the release
# and commit that the install image builds, so the client matches the server.
test-image-registration: image-registration
	docker run --rm --entrypoint sh "$(REGISTRATION_IMAGE)" -euc '\
	  echo "{\"a\":1}" | jq -e .a >/dev/null && bash --version >/dev/null && curl --version >/dev/null'
	want="kubectl-ate version $$(sed -n 's/^ARG SUBSTRATE_TAG=//p' images/substrate-install/Dockerfile | head -1) commit=$$(sed -n 's/^ARG SUBSTRATE_COMMIT=//p' images/substrate-install/Dockerfile | head -1) "; \
	got="$$(docker run --rm --entrypoint kubectl-ate "$(REGISTRATION_IMAGE)" --version)"; \
	echo "$$got"; \
	[[ "$$got" == "$$want"* ]] || { echo "expected: $$want"; exit 1; }

# Pushes the multi-arch registration image and prints its digest. CI runs it on main only.
publish-registration:
	docker buildx build --platform linux/amd64,linux/arm64 --push --tag "$(REGISTRATION_IMAGE)" --metadata-file /tmp/publish-registration-metadata.json images/substrate-registration
	@echo "Published $(REGISTRATION_IMAGE)"
	@echo "Digest: $$(python3 -c "import json; print(json.load(open('/tmp/publish-registration-metadata.json'))['containerimage.digest'])")"

# Verifies, with fake docker and kind programs, that run.sh refuses a cluster or registry name that is in use, and
# deletes only the cluster and the registry that it created, also after a failed lookup, a failed create, a late
# collision and a replaced node. It needs only bash and touches no real container.
test-integration-isolation:
	bash tests/integration/isolation-test.sh

# Installs Substrate on a kind cluster with the charts and the production images, registers a
# sample actor and checks that it suspends and resumes. It is not part of test-commit: it needs
# Docker and takes minutes. Needs docker, kubectl, helm, jq and curl. See tests/integration/.
test-integration:
	bash tests/integration/run.sh
