apiVersion: v1
kind: ServiceAccount
metadata:
  name: {{GUIDE_NAME}}-metax-vllm
  namespace: {{NAMESPACE}}
automountServiceAccountToken: false
