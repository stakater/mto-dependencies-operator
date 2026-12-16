{{/*
Names and selector labels are the Bitnami chart's, unchanged: a StatefulSet's
selector, service name and volume claim templates cannot change, and keeping
them is what lets an existing install be upgraded in place.
*/}}
{{- define "postgresql.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "postgresql.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "postgresql.selectorLabels" -}}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/name: {{ include "postgresql.name" . }}
app.kubernetes.io/component: primary
{{- end -}}

{{- define "postgresql.labels" -}}
{{ include "postgresql.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- with .Values.commonLabels }}
{{ toYaml . }}
{{- end }}
{{- end -}}

{{- define "postgresql.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- default (include "postgresql.fullname" .) .Values.serviceAccount.name -}}
{{- else -}}
{{- default "default" .Values.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{/*
The image, by digest. The pin belongs to Stakater's postgresql-18:18.7-1 only: with
another repository or tag (a different image), that image's own tag or
image.digest is used, never this digest. A mirror (image.registry) keeps it.
*/}}
{{- define "postgresql.pinnedDigest" -}}sha256:eb1cc84e770913be103a72e61f2ef383f26b4a6e8974c33151c44fcb7a9898e0{{- end -}}
{{- define "postgresql.image" -}}
{{- $repo := printf "%s/%s" .Values.image.registry .Values.image.repository | trimPrefix "/" -}}
{{- $digest := .Values.image.digest -}}
{{- if and (not $digest) (eq .Values.image.repository "stakater/ubi/postgresql-18") (eq (toString .Values.image.tag) "18.7-1") -}}
{{- $digest = include "postgresql.pinnedDigest" . -}}
{{- end -}}
{{- if $digest -}}
{{- printf "%s@%s" $repo $digest -}}
{{- else -}}
{{- printf "%s:%s" $repo (toString .Values.image.tag) -}}
{{- end -}}
{{- end -}}

{{/* Auth: global.postgresql.auth wins over auth, as in the Bitnami chart. */}}
{{- define "postgresql.auth" -}}
{{- $g := ((.Values.global).postgresql).auth | default dict -}}
{{- $a := .Values.auth | default dict -}}
{{- $gk := $g.secretKeys | default dict -}}
{{- $ak := $a.secretKeys | default dict -}}
{{- $user := coalesce $g.username $a.username "postgres" -}}
{{- $secret := coalesce $g.existingSecret $a.existingSecret "" -}}
{{- $userKey := coalesce $gk.userPasswordKey $ak.userPasswordKey "password" -}}
{{- $adminKey := coalesce $gk.adminPasswordKey $ak.adminPasswordKey "postgres-password" -}}
{{- $key := ternary $adminKey $userKey (eq $user "postgres") -}}
{{- toYaml (dict
  "username" $user
  "database" (coalesce $g.database $a.database $user)
  "existingSecret" $secret
  "secretName" (coalesce $secret (include "postgresql.fullname" .))
  "passwordKey" $key
  "password" (ternary (coalesce $g.postgresPassword $a.postgresPassword "") (coalesce $g.password $a.password "") (eq $user "postgres"))
  "userPasswordKey" $userKey
  "adminPasswordKey" $adminKey) -}}
{{- end -}}

{{/* On OpenShift (auto), the namespace decides the user and group IDs. */}}
{{- define "postgresql.openshift" -}}
{{- $mode := (((.Values.global).compatibility).openshift).adaptSecurityContext | default "auto" -}}
{{- if or (eq $mode "force") (and (eq $mode "auto") (.Capabilities.APIVersions.Has "security.openshift.io/v1")) -}}true{{- end -}}
{{- end -}}

{{- define "postgresql.containerSecurityContext" -}}
{{- $c := .Values.primary.containerSecurityContext | default dict -}}
{{- if not (include "postgresql.openshift" .) }}
runAsUser: {{ $c.runAsUser | default 1001 }}
runAsGroup: {{ $c.runAsGroup | default 1001 }}
{{- end }}
runAsNonRoot: true
readOnlyRootFilesystem: true
allowPrivilegeEscalation: false
privileged: false
capabilities:
  drop: ["ALL"]
seccompProfile:
  type: RuntimeDefault
{{- end -}}

{{/*
Refuse Bitnami features this chart does not have, rather than ignore them:
a value that silently does nothing is worse than an error.
*/}}
{{- define "postgresql.validate" -}}
{{- $p := .Values.primary | default dict -}}
{{- $refused := list -}}
{{- if and .Values.architecture (ne .Values.architecture "standalone") }}{{ $refused = append $refused "architecture: replication" }}{{ end -}}
{{- range $k := list "metrics" "backup" "tls" "ldap" -}}
{{- if (index $.Values $k | default dict).enabled }}{{ $refused = append $refused (printf "%s.enabled" $k) }}{{ end -}}
{{- end -}}
{{- range $k := list "configuration" "extendedConfiguration" "pgHbaConfiguration" "existingConfigmap" "existingExtendedConfigmap" -}}
{{- if index $p $k }}{{ $refused = append $refused (printf "primary.%s" $k) }}{{ end -}}
{{- end -}}
{{- $init := $p.initdb | default dict -}}
{{- if or $init.scripts $init.scriptsConfigMap $init.scriptsSecret }}{{ $refused = append $refused "primary.initdb.scripts (mount them at /docker-entrypoint-initdb.d with primary.extraVolumes and primary.extraVolumeMounts)" }}{{ end -}}
{{- if ($p.persistence | default dict).existingClaim }}{{ $refused = append $refused "primary.persistence.existingClaim" }}{{ end -}}
{{- if $refused -}}
{{- fail (printf "this PostgreSQL chart runs one server on Stakater's hardened image and does not support: %s" (join ", " $refused)) -}}
{{- end -}}
{{- $auth := include "postgresql.auth" . | fromYaml -}}
{{- if and (not $auth.existingSecret) (not $auth.password) -}}
{{- fail (printf "set auth.existingSecret, or the password for %q (%s)" $auth.username (ternary "auth.postgresPassword" "auth.password" (eq $auth.username "postgres"))) -}}
{{- end -}}
{{- end -}}
