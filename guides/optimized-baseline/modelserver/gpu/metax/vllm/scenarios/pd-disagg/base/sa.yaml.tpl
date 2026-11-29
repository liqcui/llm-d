apiVersion: v1
kind: ServiceAccount
metadata:
  name: {{GUIDE_NAME}}-sa
  namespace: {{NAMESPACE}}
automountServiceAccountToken: false
