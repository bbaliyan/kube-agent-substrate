{{- define "substrate-actor.labels" -}}
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/part-of: substrate-actor
substrate.actor: {{ .actor.name }}
{{- end -}}

{{- /* An ActorTemplate is immutable, so its name carries a hash of what it holds: the fields of the actor that make the template (the pick below), and the snapshot location. A field that is not in the pick, such as warm or egress, never changes the name. The substrate-registration chart builds the same name from the same values. */ -}}
{{- define "substrate-actor.templateName" -}}
{{- $actor := pick .actor "name" "atespace" "image" "command" "args" "env" "workerSelector" "resources" "wakeupProbe" "egressTrustBundle" "durableDirs" "actorNameFile" "goldenSnapshot" -}}
{{- if not .actor.egressTrustBundle }}{{- $actor = omit $actor "egressTrustBundle" -}}{{- end -}}
{{- if not .actor.durableDirs }}{{- $actor = omit $actor "durableDirs" -}}{{- end -}}
{{- if not .actor.actorNameFile }}{{- $actor = omit $actor "actorNameFile" -}}{{- end -}}
{{- if ne (toString .actor.goldenSnapshot) "false" }}{{- $actor = omit $actor "goldenSnapshot" -}}{{- end -}}
{{- $inputs := dict "actor" $actor "snapshotStorageLocation" .root.Values.snapshotStorageLocation -}}
{{- printf "%s-%s" (.actor.name | trunc 52 | trimSuffix "-") (toJson $inputs | sha256sum | trunc 10) -}}
{{- end -}}

{{- /* The ActorTemplate is a protojson object for kubectl-ate, not a Kubernetes resource. */ -}}
{{- define "substrate-actor.template" -}}
metadata:
  atespace: {{ .actor.atespace }}
  name: {{ include "substrate-actor.templateName" . }}
{{- with .actor.workerSelector }}
workerSelector:
  matchLabels: {{ toJson . }}
{{- end }}
containers:
- name: {{ .actor.name }}
  image: {{ .actor.image }}
{{- with .actor.command }}
  command: {{ toJson . }}
{{- end }}
{{- with .actor.args }}
  args: {{ toJson . }}
{{- end }}
{{- if .actor.env }}
  env:
{{- range $name, $value := .actor.env }}
  - name: {{ $name }}
    value: {{ $value | quote }}
{{- end }}
{{- end }}
{{- with .actor.wakeupProbe }}
  wakeupProbe:
    httpGet:
      path: {{ .path }}
      port: {{ .port }}
    timeoutSeconds: {{ .timeoutSeconds | default 30 }}
{{- end }}
{{- if or .actor.egressTrustBundle .actor.actorNameFile .actor.durableDirs }}
  volumeMounts:
{{- if .actor.egressTrustBundle }}
  - name: egress-trust-bundle
    mountPath: /run/ate/egress-trust-bundle
{{- end }}
{{- if .actor.actorNameFile }}
  - name: actor-name
    mountPath: /run/ate/actor
{{- end }}
{{- range $name, $path := .actor.durableDirs }}
  - name: {{ $name }}
    mountPath: {{ $path }}
{{- end }}
{{- end }}
snapshotConfig:
  storageLocation: {{ .root.Values.snapshotStorageLocation }}
  preferredFidelity: SNAPSHOT_FIDELITY_MEMORY
{{- if eq (toString .actor.goldenSnapshot) "false" }}
  goldenSnapshotConfig:
    mode: GOLDEN_SNAPSHOT_MODE_DISABLED
{{- end }}
{{- with .actor.resources }}
resources:
  limits:
{{- with .cpuMillicores }}
    cpuMillicores: {{ . }}
{{- end }}
{{- with .memoryBytes }}
    memoryBytes: {{ . | int64 }}
{{- end }}
{{- end }}
{{- if or .actor.egressTrustBundle .actor.actorNameFile .actor.durableDirs }}
volumes:
{{- if .actor.egressTrustBundle }}
- name: egress-trust-bundle
  systemInfo:
    dataSources:
    - trustBundle:
        names:
        - egress-mitm.ate.dev
        - system-roots.ate.dev
        path: trust-bundle.pem
{{- end }}
{{- if .actor.actorNameFile }}
- name: actor-name
  systemInfo:
    dataSources:
    - actorMetadata:
        items:
        - field: ACTOR_METADATA_FIELD_NAME
          path: name
{{- end }}
{{- range $name, $_ := .actor.durableDirs }}
- name: {{ $name }}
  durableDir: {}
{{- end }}
{{- end }}
{{- end -}}

{{- /* The ports of an egress rule, as a JSON list. The server fills in the port of an http rule (80) and of an https rule (443). The policy that the chart renders must hold the same list, or the registration Job finds a difference and updates the policy on every run. A tlsPassthrough rule has no default. */ -}}
{{- define "substrate-actor.ports" -}}
{{- if .ports -}}
{{- toJson .ports -}}
{{- else if eq .protocol "http" -}}
[80]
{{- else if eq .protocol "https" -}}
[443]
{{- else -}}
[]
{{- end -}}
{{- end -}}

{{- define "substrate-actor.egress" -}}
metadata:
  atespace: {{ .actor.atespace }}
  name: default
rules:
{{- range .actor.egress }}
- {{ .protocol }}:
    hostnames: {{ toJson .hostnames }}
{{- with include "substrate-actor.ports" . | fromJsonArray }}
    ports:
      numbers: {{ toJson . }}
{{- end }}
{{- with include "substrate-actor.credentialHeaders" . | fromJsonArray }}
    effects:
      replaceHeaders:
{{- range . }}
      - header: {{ toYaml .header }}
{{- with .prefix }}
        prefix: {{ . | quote }}
{{- end }}
{{- with .credentialUri }}
        credentialUri: {{ . }}
{{- end }}
{{- with .actorJwt }}
        actorJwt: {{ toJson . }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end -}}

{{- /* The headers that one egress rule replaces, as a JSON list, from `credential` (one header) or `credentials` (a list). Upstream refuses a repeated header name, compared without case. The schema limits the list to 16 headers. */ -}}
{{- define "substrate-actor.credentialHeaders" -}}
{{- $headers := list -}}
{{- $seen := dict -}}
{{- if and (hasKey . "credential") (hasKey . "credentials") -}}
{{- fail (printf "egress rule for %s: set credential or credentials, not both" (join "," .hostnames)) -}}
{{- end -}}
{{- range (default (list) (ternary (list .credential) .credentials (hasKey . "credential"))) -}}
{{- $name := lower .header -}}
{{- if hasKey $seen $name -}}
{{- fail (printf "egress rule for %s: the header %s is set more than once" (join "," $.hostnames) .header) -}}
{{- end -}}
{{- $_ := set $seen $name true -}}
{{- $header := dict "header" .header -}}
{{- with .credentialUri }}{{- $_ := set $header "credentialUri" . -}}{{- end -}}
{{- /* The server returns an int64 as a string. With a number here, the registration Job finds a difference and updates the policy on every run. */ -}}
{{- with .actorJwt }}{{- $_ := set $header "actorJwt" (dict "audiences" .audiences "expirationSeconds" (.expirationSeconds | int64 | toString)) -}}{{- end -}}
{{- with .prefix }}{{- $_ := set $header "prefix" . -}}{{- end -}}
{{- $headers = append $headers $header -}}
{{- end -}}
{{- toJson $headers -}}
{{- end -}}

{{- /* The egress policy changes in place, so it has its own hash. The substrate-registration chart builds the same hash. */ -}}
{{- define "substrate-actor.egressHash" -}}
{{- toJson (default (list) .actor.egress) | sha256sum | trunc 10 -}}
{{- end -}}

{{- /* The same policy as "substrate-actor.egress", as JSON, so a client can compare it with the live policy. */ -}}
{{- define "substrate-actor.egressJson" -}}
{{- $rules := list -}}
{{- range .actor.egress -}}
{{- $protocol := .protocol -}}
{{- $rule := dict "hostnames" .hostnames -}}
{{- with include "substrate-actor.ports" . | fromJsonArray }}{{- $_ := set $rule "ports" (dict "numbers" .) -}}{{- end -}}
{{- with include "substrate-actor.credentialHeaders" . | fromJsonArray -}}
{{- $_ := set $rule "effects" (dict "replaceHeaders" .) -}}
{{- end -}}
{{- $rules = append $rules (dict $protocol $rule) -}}
{{- end -}}
{{- toJson (dict "metadata" (dict "atespace" $.actor.atespace "name" "default") "rules" $rules) -}}
{{- end -}}
