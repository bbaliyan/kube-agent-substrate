{{- define "substrate-install.fullname" -}}
{{- if contains .Chart.Name .Release.Name -}}
{{- .Release.Name | trunc 40 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 40 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "substrate-install.serviceAccountName" -}}
{{- default (include "substrate-install.fullname" .) .Values.serviceAccount.name -}}
{{- end -}}

{{- define "substrate-install.labels" -}}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/part-of: substrate-install
{{- end -}}

{{- define "substrate-install.image" -}}
{{ .Values.image.repository }}@{{ .Values.image.digest }}
{{- end -}}

{{- /* The snapshot location. A value in config.storage must stay inside the bucket of the profile. */ -}}
{{- define "substrate-install.snapshotLocation" -}}
{{- $prefix := printf "s3://%s/" .Values.storage.bucket -}}
{{- $set := dig "storage" "snapshotLocation" "" .Values.config -}}
{{- if and $set (ne $set (trimSuffix "/" $prefix)) (not (hasPrefix $prefix $set)) -}}
{{- fail (printf "config.storage.snapshotLocation %q is outside the bucket: it must be s3://%s or start with %s" $set .Values.storage.bucket $prefix) -}}
{{- end -}}
{{- default $prefix $set -}}
{{- end -}}

{{- /* The Secret that holds the S3 keys: the name you set, or the default when an ExternalSecret creates it. */ -}}
{{- define "substrate-install.s3SecretName" -}}
{{- $creds := .Values.storage.s3Compatible.credentials -}}
{{- if $creds.secretName -}}
{{- $creds.secretName -}}
{{- else if $creds.externalSecret.enabled -}}
substrate-s3-credentials
{{- else -}}
{{- fail "storage.profile s3-compatible needs credentials.secretName or credentials.externalSecret.enabled" -}}
{{- end -}}
{{- end -}}

{{- /* The ConfigMap that ate-setup mounts as the roots of the egress gateway (NAME or NAME/KEY), or empty. Upstream reads it from the install document, so the chart passes it on and checks only the conflict with egress.trustedCaPem. */ -}}
{{- define "substrate-install.nativeEgressCa" -}}
{{- trim (dig "atenet" "egress" "upstreamCABundleConfigMap" "" .Values.config) -}}
{{- end -}}

{{- /* "true" when env has an entry that sets the native upstream CA bundle of ate-setup by its environment variable. */ -}}
{{- define "substrate-install.envEgressCa" -}}
{{- range .Values.env -}}
{{- if eq (toString .name) "ATE_EGRESS_UPSTREAM_CA_BUNDLE_CONFIGMAP" -}}true{{- end -}}
{{- end -}}
{{- end -}}

{{- /* The install document. The chart sets the image source and the sandbox class, so a value cannot change them. */ -}}
{{- define "substrate-install.document" -}}
{{- $native := include "substrate-install.nativeEgressCa" . -}}
{{- $fromEnv := include "substrate-install.envEgressCa" . -}}
{{- if and $native $fromEnv -}}
{{- fail "config.atenet.egress.upstreamCABundleConfigMap and the environment variable ATE_EGRESS_UPSTREAM_CA_BUNDLE_CONFIGMAP both set the roots of the egress gateway. Set one of them." -}}
{{- end -}}
{{- if and (or $native $fromEnv) (trim .Values.egress.trustedCaPem) -}}
{{- fail "egress.trustedCaPem and the native upstream CA bundle (config.atenet.egress.upstreamCABundleConfigMap or the environment variable ATE_EGRESS_UPSTREAM_CA_BUNDLE_CONFIGMAP) both set the roots of the egress gateway. Set one of them." -}}
{{- end -}}
{{- $doc := deepCopy .Values.config -}}
{{- $_ := set $doc "context" (include "substrate-install.contextName" .) -}}
{{- /* ate-setup models a cluster that is not kind as GCS and needs these two. S3 uses neither, so a value cannot change them. */ -}}
{{- $gcp := default (dict) $doc.gcp -}}
{{- $_ = set $gcp "projectID" "unused-placeholder" -}}
{{- $_ = set $doc "gcp" $gcp -}}
{{- $storage := default (dict) $doc.storage -}}
{{- $_ = set $storage "snapshotLocation" (include "substrate-install.snapshotLocation" .) -}}
{{- $_ = set $storage "transferGSAName" "unused-placeholder" -}}
{{- $_ = set $storage "bucketName" .Values.storage.bucket -}}
{{- $_ = set $doc "storage" $storage -}}
{{- $_ = set $doc "apiVersion" "install.ate.dev/v1alpha1" -}}
{{- $_ = set $doc "kind" "SubstrateInstall" -}}
{{- $_ = set $doc "images" (dict "repo" .Values.substrate.imageRepository "tag" .Values.substrate.version) -}}
{{- $_ = set $doc "sandboxClasses" "gvisor" -}}
{{- toYaml $doc -}}
{{- end -}}

{{- /* The context name that the kubeconfig defines and the install document selects. */ -}}
{{- define "substrate-install.contextName" -}}in-cluster{{- end -}}

{{- /* ate-setup reads this file through KUBECONFIG. It names the service account of the Job pod. */ -}}
{{- define "substrate-install.kubeconfig" -}}
apiVersion: v1
kind: Config
clusters:
  - name: {{ include "substrate-install.contextName" . }}
    cluster:
      server: https://kubernetes.default.svc
      certificate-authority: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt
users:
  - name: installer
    user:
      tokenFile: /var/run/secrets/kubernetes.io/serviceaccount/token
contexts:
  - name: {{ include "substrate-install.contextName" . }}
    context:
      cluster: {{ include "substrate-install.contextName" . }}
      user: installer
current-context: {{ include "substrate-install.contextName" . }}
{{- end -}}

{{- /* The storage patch: a Component that sets the object store backend on the two containers that read it, the plugin sidecar of ate-api-server and the plugin sidecar of atelet. The atelet container is left alone: in v1.0.1 it exits if ATE_STORAGE_BACKEND is set on it. The test operations stop the install if upstream moves the sidecar. */ -}}
{{- define "substrate-install.storagePatch" -}}
{{- $s := .Values.storage -}}
{{- if not (has $s.profile (list "aws" "s3-compatible")) -}}
{{- fail (printf "storage.profile %q is unknown: use aws or s3-compatible" $s.profile) -}}
{{- end -}}
{{- $env := list (dict "name" "ATE_STORAGE_BACKEND" "value" "s3") (dict "name" "AWS_REGION" "value" $s.region) -}}
{{- if eq $s.profile "s3-compatible" -}}
{{- $s3 := $s.s3Compatible -}}
{{- if not $s3.endpoint -}}
{{- fail "storage.profile s3-compatible needs storage.s3Compatible.endpoint" -}}
{{- end -}}
{{- $secret := include "substrate-install.s3SecretName" . -}}
{{- $env = concat $env (list
    (dict "name" "AWS_ENDPOINT_URL" "value" $s3.endpoint)
    (dict "name" "AWS_S3_USE_PATH_STYLE" "value" (toString $s3.pathStyle))
    (dict "name" "AWS_ACCESS_KEY_ID" "valueFrom" (dict "secretKeyRef" (dict "name" $secret "key" $s3.credentials.accessKeyKey)))
    (dict "name" "AWS_SECRET_ACCESS_KEY" "valueFrom" (dict "secretKeyRef" (dict "name" $secret "key" $s3.credentials.secretKeyKey)))) -}}
{{- end -}}
{{- $patches := list -}}
{{- range $w := list (dict "kind" "Deployment" "name" "ate-api-server") (dict "kind" "DaemonSet" "name" "atelet") -}}
{{- $guard := list
    (dict "op" "test" "path" "/spec/template/spec/initContainers/0/name" "value" "objectstore-plugin")
    (dict "op" "test" "path" "/spec/template/spec/initContainers/0/env/0/name" "value" "ATE_STORAGE_BACKEND") -}}
{{- $merge := dict "apiVersion" "apps/v1" "kind" $w.kind "metadata" (dict "name" $w.name) "spec" (dict "template" (dict "spec" (dict "initContainers" (list (dict "name" "objectstore-plugin" "env" $env))))) -}}
{{- $target := dict "kind" $w.kind "name" $w.name -}}
{{- $patches = concat $patches (list (dict "target" $target "patch" (toYaml $guard)) (dict "target" $target "patch" (toYaml $merge))) -}}
{{- end -}}
# Generated from the storage values. Do not edit.
# Workaround: the object store backend must be explicit on each container that
# reads it. Upstream issues: agent-substrate/substrate#3668 and #2378.
{{ toYaml (dict "apiVersion" "kustomize.config.k8s.io/v1alpha1" "kind" "Component" "patches" $patches) }}
{{- end -}}

{{- /* The Postgres sizing patch: a Component for the StatefulSet of the bundled Postgres. It is not part of the base kustomization: ate-setup applies postgres/postgres.yaml on its own, so the Job renders this Component over that file (see the job). The merge patch has no target, so kustomize fails the build if no StatefulSet named postgres exists. The test operations stop the install if upstream moves the container or the volume claim. */ -}}
{{- define "substrate-install.postgresPatch" -}}
{{- $pg := .Values.postgres -}}
{{- $target := dict "kind" "StatefulSet" "name" "postgres" -}}
{{- $guard := list
    (dict "op" "test" "path" "/spec/template/spec/containers/0/name" "value" "postgres")
    (dict "op" "test" "path" "/spec/volumeClaimTemplates/0/metadata/name" "value" "data")
    (dict "op" "replace" "path" "/spec/volumeClaimTemplates/0/spec/resources/requests/storage" "value" $pg.storage) -}}
{{- $merge := dict "apiVersion" "apps/v1" "kind" "StatefulSet" "metadata" (dict "name" "postgres" "namespace" "ate-system") "spec" (dict "template" (dict "spec" (dict "containers" (list (dict "name" "postgres" "resources" (deepCopy $pg.resources)))))) -}}
# Generated from the postgres values. Do not edit.
# Workaround: upstream hardcodes the sizing of the bundled Postgres.
# Upstream issues: agent-substrate/substrate#3167 and #3168.
{{ toYaml (dict "apiVersion" "kustomize.config.k8s.io/v1alpha1" "kind" "Component" "patches" (list (dict "patch" (toYaml $merge)) (dict "target" $target "patch" (toYaml $guard)))) }}
{{- end -}}

{{- /* The SELinux patch: a Component that sets selinux.type (and selinux.level) on the atelet pods. A type other than spc_t needs a level: without one, containerd gives each container of the pod its own MCS categories and the object-store plugin cannot read the pod files. On nodes that enforce SELinux, atelet runs as container_t and cannot write /var/lib/ate on the host, so it exits at start. The merge patch has no target, so kustomize fails the build if no DaemonSet named atelet exists. */ -}}
{{- define "substrate-install.seLinuxPatch" -}}
{{- $options := dict "type" .Values.selinux.type -}}
{{- if .Values.selinux.level -}}
{{- $_ := set $options "level" .Values.selinux.level -}}
{{- else if ne .Values.selinux.type "spc_t" -}}
{{- fail (printf "selinux.level is required when selinux.type is %s: without a level, each container of the atelet pod gets different MCS categories and the object-store plugin cannot read the pod files. Set a level such as s0:c100,c200, or use spc_t." .Values.selinux.type) -}}
{{- end -}}
{{- $podSpec := dict "securityContext" (dict "seLinuxOptions" $options) -}}
{{- if ne .Values.selinux.type "spc_t" -}}
{{- /* A confined type cannot connect to the kubelet socket, so the device plugin would log an error every 5 seconds. Without the plugin directory, atelet logs once and skips the plugin. Deleting an item that upstream has dropped does nothing. If upstream renames both the volume and the mount path, the patch does nothing and the errors come back. */ -}}
{{- $_ := set $podSpec "volumes" (list (dict "name" "device-plugins" "$patch" "delete")) -}}
{{- $_ = set $podSpec "containers" (list (dict "name" "atelet" "volumeMounts" (list (dict "mountPath" "/var/lib/kubelet/device-plugins" "$patch" "delete")))) -}}
{{- end -}}
{{- $merge := dict "apiVersion" "apps/v1" "kind" "DaemonSet" "metadata" (dict "name" "atelet" "namespace" "ate-system") "spec" (dict "template" (dict "spec" $podSpec)) -}}
# Generated from the selinux values. Do not edit.
# Workaround: atelet pods run as container_t on SELinux nodes and cannot write /var/lib/ate.
# Upstream issue: agent-substrate/substrate#3597.
{{- if ne .Values.selinux.type "spc_t" }}
# Workaround: atelet retries the device plugin registration at ERROR every 5 seconds, with no back-off and no switch.
# Upstream issue: agent-substrate/substrate#4351.
{{- end }}
{{ toYaml (dict "apiVersion" "kustomize.config.k8s.io/v1alpha1" "kind" "Component" "patches" (list (dict "patch" (toYaml $merge)))) }}
{{- end -}}

{{- /* The snapshot detach patch: a Component that adds --snapshot-detach-delay to atelet. The value is whole minutes or hours, so the render can check the floor: atelet refuses a delay below its --snapshot-upload-delay, 5 minutes by default. The test operation stops the install if upstream moves the atelet container. */ -}}
{{- define "substrate-install.snapshotDetachPatch" -}}
{{- $delay := .Values.atelet.snapshotDetachDelay -}}
{{- $minutes := ternary (mul 60 (trimSuffix "h" $delay | atoi)) (trimSuffix "m" $delay | atoi) (hasSuffix "h" $delay) -}}
{{- if lt $minutes 5 -}}
{{- fail (printf "atelet.snapshotDetachDelay %q is below 5m: atelet refuses a detach delay below its snapshot upload delay of 5 minutes" $delay) -}}
{{- end -}}
{{- $target := dict "kind" "DaemonSet" "name" "atelet" -}}
{{- $ops := list
    (dict "op" "test" "path" "/spec/template/spec/containers/0/name" "value" "atelet")
    (dict "op" "add" "path" "/spec/template/spec/containers/0/args/-" "value" (printf "--snapshot-detach-delay=%s" $delay)) -}}
# Generated from the atelet values. Do not edit.
{{ toYaml (dict "apiVersion" "kustomize.config.k8s.io/v1alpha1" "kind" "Component" "patches" (list (dict "target" $target "patch" (toYaml $ops)))) }}
{{- end -}}

{{- /* The egress CA patch: a Component that mounts the trust-manager bundle over the file the egress gateway reads to check upstream certificates. The pod annotation holds a hash of the PEM, so a change of the CA rolls the gateway: a file mounted with subPath does not update in a running pod. The test operation stops the install if upstream moves the envoy container. */ -}}
{{- define "substrate-install.egressCaPatch" -}}
{{- $target := dict "kind" "Deployment" "name" "atenet-egress" -}}
{{- $guard := list (dict "op" "test" "path" "/spec/template/spec/containers/0/name" "value" "envoy") -}}
{{- $merge := dict "apiVersion" "apps/v1" "kind" "Deployment" "metadata" (dict "name" "atenet-egress" "namespace" "ate-system") "spec" (dict "template" (dict
    "metadata" (dict "annotations" (dict "substrate-install/egress-ca-sha256" (.Values.egress.trustedCaPem | trim | sha256sum)))
    "spec" (dict
      "volumes" (list (dict "name" "egress-ca-bundle" "configMap" (dict "name" (include "substrate-install.egressCaName" .) "items" (list (dict "key" "ca-certificates.crt" "path" "ca-certificates.crt")))))
      "containers" (list (dict "name" "envoy" "volumeMounts" (list (dict "name" "egress-ca-bundle" "mountPath" "/etc/ssl/certs/ca-certificates.crt" "subPath" "ca-certificates.crt" "readOnly" true))))))) -}}
# Generated from the egress values. Do not edit.
# Workaround: the egress gateway trusts the public roots only, and has no input for a private CA.
{{ toYaml (dict "apiVersion" "kustomize.config.k8s.io/v1alpha1" "kind" "Component" "patches" (list (dict "target" $target "patch" (toYaml $guard)) (dict "patch" (toYaml $merge)))) }}
{{- end -}}

{{- /* True when the otlp values change the OTLP export of upstream. */ -}}
{{- define "substrate-install.otelChanged" -}}
{{- if or (not .Values.otlp.enabled) (trim .Values.otlp.endpoint) -}}true{{- end -}}
{{- end -}}

{{- /* TODO(agent-substrate/substrate#1258): upstream points the default OTLP export at a collector that exists only on GKE. When a release fixes that, delete the OTLP workaround: the patches 27, 28 and 29, the patch-otel step, the otlp values and their schema, tests and README sections. The row of #1258 in the workaround ledger of the README lists it. */ -}}

{{- /* The OTLP patch: a Component for the ate-otel-config ConfigMap, which every control plane component reads with envFrom and atecontroller copies to the worker pods. With an endpoint, it replaces the collector address. With otlp.enabled false, it removes the address, which also stops the OTLP relay of atelet and the tracing of Envoy in atenet-router, and it selects no OTLP exporter: the control plane serves its metrics for a Prometheus scrape only. The merge patch has no target, so kustomize fails the build if no ConfigMap named ate-otel-config exists. The test operation fails it if upstream changes the address, so a release that fixes the default gets this patch reviewed again. A replace or remove of a missing key does not fail in kustomize. */ -}}
{{- define "substrate-install.otelPatch" -}}
{{- $o := .Values.otlp -}}
{{- $endpoint := trim $o.endpoint -}}
{{- if and (not $o.enabled) $endpoint -}}
{{- fail "otlp.endpoint is set but otlp.enabled is false: set one of them" -}}
{{- end -}}
{{- if dig "otlpEndpoint" "" .Values.config -}}
{{- fail "config.otlpEndpoint and the otlp values both change the OTLP export: use otlp.endpoint. ate-setup applies config.otlpEndpoint after the install and restarts the control plane on each run." -}}
{{- end -}}
{{- $key := "/data/OTEL_EXPORTER_OTLP_ENDPOINT" -}}
{{- $target := dict "kind" "ConfigMap" "name" "ate-otel-config" -}}
{{- $guard := list (dict "op" "test" "path" $key "value" "http://opentelemetry-collector.gke-managed-otel.svc.cluster.local:4317") -}}
{{- $data := dict "OTEL_EXPORTER_OTLP_ENDPOINT" $endpoint -}}
{{- if not $o.enabled -}}
{{- $guard = append $guard (dict "op" "remove" "path" $key) -}}
{{- $data = dict "OTEL_TRACES_EXPORTER" "none" "OTEL_LOGS_EXPORTER" "none" "OTEL_METRICS_EXPORTER" "prometheus" "ATE_WORKER_OTEL_TRACES_EXPORTER" "none" "ATE_WORKER_OTEL_LOGS_EXPORTER" "none" "ATE_WORKER_OTEL_METRICS_EXPORTER" "none" -}}
{{- end -}}
{{- $merge := dict "apiVersion" "v1" "kind" "ConfigMap" "metadata" (dict "name" "ate-otel-config" "namespace" "ate-system") "data" $data -}}
# Generated from the otlp values. Do not edit.
# Workaround: upstream sends OTLP to a collector address that exists only on GKE.
# Upstream issue: agent-substrate/substrate#1258.
{{ toYaml (dict "apiVersion" "kustomize.config.k8s.io/v1alpha1" "kind" "Component" "patches" (list (dict "target" $target "patch" (toYaml $guard)) (dict "patch" (toYaml $merge)))) }}
{{- end -}}

{{- /* The OTLP restart patch: a Component of the base kustomization that puts a hash of the otlp values on the pod templates of the components that read ate-otel-config with envFrom. A pod reads envFrom only at start, so without the hash a change of the otlp values reaches a running cluster only when each pod restarts by chance. The merge patches have no target, so kustomize fails the build if upstream renames one of them. atenet-egress also reads the ConfigMap, but ate-setup applies it on its own, so patch 29-otel-restart-egress carries its hash. ate-controller writes the settings into the worker Deployments, so they roll when it restarts. */ -}}
{{- define "substrate-install.otelHash" -}}
{{- dict "enabled" .Values.otlp.enabled "endpoint" (trim .Values.otlp.endpoint) | toJson | sha256sum -}}
{{- end -}}

{{- define "substrate-install.otelRestartPatch" -}}
{{- $hash := include "substrate-install.otelHash" . -}}
{{- $patches := list -}}
{{- range list (list "Deployment" "ate-api-server") (list "Deployment" "ate-controller") (list "Deployment" "atenet-router") (list "DaemonSet" "atelet") -}}
{{- $merge := dict "apiVersion" "apps/v1" "kind" (index . 0) "metadata" (dict "name" (index . 1) "namespace" "ate-system") "spec" (dict "template" (dict "metadata" (dict "annotations" (dict "substrate-install/otel-sha256" $hash)))) -}}
{{- $patches = append $patches (dict "patch" (toYaml $merge)) -}}
{{- end -}}
# Generated from the otlp values. Do not edit.
{{ toYaml (dict "apiVersion" "kustomize.config.k8s.io/v1alpha1" "kind" "Component" "patches" $patches) }}
{{- end -}}

{{- /* The same hash for atenet-egress, which the Job builds on its own (see egressBuild). */ -}}
{{- define "substrate-install.otelRestartEgressPatch" -}}
{{- $merge := dict "apiVersion" "apps/v1" "kind" "Deployment" "metadata" (dict "name" "atenet-egress" "namespace" "ate-system") "spec" (dict "template" (dict "metadata" (dict "annotations" (dict "substrate-install/otel-sha256" (include "substrate-install.otelHash" .))))) -}}
# Generated from the otlp values. Do not edit.
{{ toYaml (dict "apiVersion" "kustomize.config.k8s.io/v1alpha1" "kind" "Component" "patches" (list (dict "patch" (toYaml $merge)))) }}
{{- end -}}

{{- /* The same hash for the bundled credential provider. Since v1.1.0 it reads ate-otel-config with envFrom. ate-setup applies its manifest on its own, and only when the k8s.io provider is selected, so the Job builds it separately (see providerBuild). The hash covers the otlp values only: a change of the namespace policy ConfigMap rolls nothing, and the provider rereads that policy from the mounted file. */ -}}
{{- define "substrate-install.otelRestartProviderPatch" -}}
{{- $merge := dict "apiVersion" "apps/v1" "kind" "Deployment" "metadata" (dict "name" "k8s-credential-provider" "namespace" "ate-system") "spec" (dict "template" (dict "metadata" (dict "annotations" (dict "substrate-install/otel-sha256" (include "substrate-install.otelHash" .))))) -}}
# Generated from the otlp values. Do not edit.
{{ toYaml (dict "apiVersion" "kustomize.config.k8s.io/v1alpha1" "kind" "Component" "patches" (list (dict "patch" (toYaml $merge)))) }}
{{- end -}}

{{- /* True when the Job builds the egress manifest: for the CA, the OTLP hash, or both. */ -}}
{{- define "substrate-install.egressBuilt" -}}
{{- if or (trim .Values.egress.trustedCaPem) (include "substrate-install.otelChanged" .) -}}true{{- end -}}
{{- end -}}

{{- /* The kustomization that applies the OTLP patch to the OTLP ConfigMap. The Job builds it over that manifest. */ -}}
{{- define "substrate-install.otelBuild" -}}
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../ate-otel-config.yaml
components:
  - ../patches/27-otel-export
{{- end -}}

{{- /* The name of the Bundle and of the config map that trust-manager makes from it. */ -}}
{{- define "substrate-install.egressCaName" -}}egress-ca-bundle{{- end -}}

{{- /* Every patch Component by directory name: the files in patches/ and the generated ones. */ -}}
{{- define "substrate-install.patchFiles" -}}
{{- $files := dict -}}
{{- range $path, $_ := .Files.Glob "patches/*/kustomization.yaml" -}}
{{- $_ := set $files (base (dir $path)) ($.Files.Get $path) -}}
{{- end -}}
{{- $_ := set $files "20-storage-profile" (include "substrate-install.storagePatch" .) -}}
{{- $_ = set $files "30-postgres-sizing" (include "substrate-install.postgresPatch" .) -}}
{{- if .Values.selinux.enabled -}}
{{- $_ = set $files "25-atelet-selinux" (include "substrate-install.seLinuxPatch" .) -}}
{{- end -}}
{{- if .Values.atelet.snapshotDetachDelay -}}
{{- $_ = set $files "15-atelet-snapshot-detach-delay" (include "substrate-install.snapshotDetachPatch" .) -}}
{{- end -}}
{{- if (trim .Values.egress.trustedCaPem) -}}
{{- $_ = set $files "26-egress-trusted-ca" (include "substrate-install.egressCaPatch" .) -}}
{{- end -}}
{{- if include "substrate-install.otelChanged" . -}}
{{- $_ = set $files "27-otel-export" (include "substrate-install.otelPatch" .) -}}
{{- $_ = set $files "28-otel-restart" (include "substrate-install.otelRestartPatch" .) -}}
{{- $_ = set $files "29-otel-restart-egress" (include "substrate-install.otelRestartEgressPatch" .) -}}
{{- $_ = set $files "31-otel-restart-provider" (include "substrate-install.otelRestartProviderPatch" .) -}}
{{- end -}}
{{- toJson $files -}}
{{- end -}}

{{- /* The patch directories in the order of their names. Each holds one kustomize Component. */ -}}
{{- define "substrate-install.patchNames" -}}
{{- toJson (keys (include "substrate-install.patchFiles" . | fromJson) | sortAlpha) -}}
{{- end -}}

{{- /* The kustomization that applies the Postgres patch to the Postgres manifest. The Job builds it over that manifest. */ -}}
{{- define "substrate-install.postgresBuild" -}}
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../postgres/postgres.yaml
components:
  - ../patches/30-postgres-sizing
{{- end -}}

{{- /* The kustomization that applies the egress patches to the egress manifest: the CA and the OTLP hash. The Job builds it over a copy of that manifest (see the job). */ -}}
{{- define "substrate-install.egressBuild" -}}
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../egress-input.yaml
components:
{{- if (trim .Values.egress.trustedCaPem) }}
  - ../patches/26-egress-trusted-ca
{{- end }}
{{- if include "substrate-install.otelChanged" . }}
  - ../patches/29-otel-restart-egress
{{- end }}
{{- end -}}

{{- /* The kustomization that puts the OTLP hash on the bundled credential provider. The Job builds it over the manifest of the provider. */ -}}
{{- define "substrate-install.providerBuild" -}}
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../../egress-credential-injection/k8s-credential-provider.yaml
components:
  - ../patches/31-otel-restart-provider
{{- end -}}

{{- /* The patches for the base kustomization. The Postgres, egress CA and OTLP patches are not among them: ate-setup applies each of those manifests on its own, so the Job builds each one over its file. */ -}}
{{- define "substrate-install.basePatchNames" -}}
{{- toJson (without (include "substrate-install.patchNames" . | fromJsonArray) "30-postgres-sizing" "26-egress-trusted-ca" "27-otel-export" "29-otel-restart-egress" "31-otel-restart-provider") -}}
{{- end -}}

{{- /* Everything the Job reads from the config map, as JSON. */ -}}
{{- define "substrate-install.configData" -}}
{{- $data := dict "substrate-install.yaml" (include "substrate-install.document" .) "kubeconfig" (include "substrate-install.kubeconfig" .) "pg-build" (include "substrate-install.postgresBuild" .) -}}
{{- range $name, $content := include "substrate-install.patchFiles" . | fromJson -}}
{{- $_ := set $data (printf "patch-%s" $name) $content -}}
{{- end -}}
{{- if include "substrate-install.egressBuilt" . -}}
{{- $_ := set $data "egress-build" (include "substrate-install.egressBuild" .) -}}
{{- end -}}
{{- if include "substrate-install.otelChanged" . -}}
{{- $_ := set $data "otel-build" (include "substrate-install.otelBuild" .) -}}
{{- $_ = set $data "provider-build" (include "substrate-install.providerBuild" .) -}}
{{- end -}}
{{- toJson $data -}}
{{- end -}}

{{- /* Names the Job and its config map. A change to anything in the pod spec gives a new name. The same inputs find the Job already there. */ -}}
{{- define "substrate-install.hash" -}}
{{- $inputs := dict "image" (include "substrate-install.image" .) "data" (include "substrate-install.configData" . | fromJson) "env" .Values.env "resources" .Values.resources "nodeSelector" .Values.nodeSelector "tolerations" .Values.tolerations "serviceAccount" (include "substrate-install.serviceAccountName" .) "backoffLimit" .Values.backoffLimit "activeDeadlineSeconds" .Values.activeDeadlineSeconds -}}
{{- toJson $inputs | sha256sum | trunc 10 -}}
{{- end -}}

{{- define "substrate-install.containerSecurity" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop: [ALL]
{{- end -}}
