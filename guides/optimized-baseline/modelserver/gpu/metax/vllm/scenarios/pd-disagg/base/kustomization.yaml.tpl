apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: {{NAMESPACE}}
generatorOptions:
  disableNameSuffixHash: true
configMapGenerator:
  - name: vllm-pd-scripts
    files:
      - prefill.sh
      - decode.sh
      - proxy.py
resources:
  - sa.yaml
  - services.yaml
  - prefill.yaml
  - decode.yaml
  - proxy.yaml
