{{- define "apiary.labels" -}}
app.kubernetes.io/name: apiary
app.kubernetes.io/part-of: toolhive
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "apiary.selector" -}}
app.kubernetes.io/name: apiary
{{- end }}

{{- define "apiary.image" -}}
{{ required "image.tag is required (tag@digest)" .Values.image.tag | printf "%s:%s" .Values.image.repository }}
{{- end }}

{{- /* ESO defaults spelled out so Argo CD doesn't report drift on them. */}}
{{- define "apiary.esDefaults" }}
        conversionStrategy: Default
        decodingStrategy: None
        metadataPolicy: None
{{- end }}
