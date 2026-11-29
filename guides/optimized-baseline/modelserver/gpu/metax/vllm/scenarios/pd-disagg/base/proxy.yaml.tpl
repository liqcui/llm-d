# PD 分离 — CPU PD Proxy（vLLM disaggregated-serving 握手）
# 客户端请求：先发 prefill（max_tokens=1 + do_remote_decode），拿到 KV 描述符后
# 再把原始请求连同描述符发给 decode，由 decode 经 NIXL 拉取 KV。
# EPP 的 InferencePool 只选本 Deployment（llm-d.ai/guide=vllm-pd）。
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{GUIDE_NAME}}-proxy
  namespace: {{NAMESPACE}}
  labels:
    app: vllm-pd-proxy
    llm-d.ai/role: router
    llm-d.ai/guide: vllm-pd
    llm-d.ai/model: {{MODEL_LABEL}}
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: vllm-pd-proxy
  template:
    metadata:
      labels:
        app: vllm-pd-proxy
        llm-d.ai/role: router
        llm-d.ai/guide: vllm-pd
        llm-d.ai/model: {{MODEL_LABEL}}
    spec:
      serviceAccountName: {{GUIDE_NAME}}-sa
      terminationGracePeriodSeconds: 30
      containers:
        - name: proxy
          image: {{MODEL_SERVER_IMAGE}}
          imagePullPolicy: IfNotPresent
          command: ["/opt/conda/bin/python", "/scripts/proxy.py"]
          env:
            - name: PREFILL_URL
              value: "http://{{GUIDE_NAME}}-prefill:8000"
            - name: DECODE_URL
              value: "http://{{GUIDE_NAME}}-decode:8000"
            - name: PORT
              value: "8000"
            - name: PYTHONUNBUFFERED
              value: "1"
          ports:
            - name: http
              containerPort: 8000
              protocol: TCP
          resources:
            requests:
              cpu: "2"
              memory: 4Gi
            limits:
              cpu: "4"
              memory: 8Gi
          volumeMounts:
            - name: scripts
              mountPath: /scripts
              readOnly: true
          readinessProbe:
            httpGet:
              path: /health
              port: http
            initialDelaySeconds: 5
            periodSeconds: 10
            timeoutSeconds: 15
            failureThreshold: 240
      volumes:
        - name: scripts
          configMap:
            name: vllm-pd-scripts
            defaultMode: 493
