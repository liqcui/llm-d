# PD 内部服务：仅 Proxy 使用；EPP 的 InferencePool 不选这两个 Service 的 Pod。
apiVersion: v1
kind: Service
metadata:
  name: {{GUIDE_NAME}}-prefill
  namespace: {{NAMESPACE}}
spec:
  selector:
    app: vllm-pd-prefill
  ports:
    - name: http
      port: 8000
      targetPort: 8000
---
apiVersion: v1
kind: Service
metadata:
  name: {{GUIDE_NAME}}-decode
  namespace: {{NAMESPACE}}
spec:
  selector:
    app: vllm-pd-decode
  ports:
    - name: http
      port: 8000
      targetPort: 8000
