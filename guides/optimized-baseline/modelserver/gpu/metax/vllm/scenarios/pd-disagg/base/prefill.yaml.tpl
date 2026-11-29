# PD 分离 — Prefill（KV producer）
# 每 Pod 8 卡（TP8），与 decode 必须同 tokenizer/TP/max-model-len。
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{GUIDE_NAME}}-prefill
  namespace: {{NAMESPACE}}
  labels:
    app: vllm-pd-prefill
    llm-d.ai/role: prefill
    llm-d.ai/guide: vllm-pd-internal
    llm-d.ai/model: {{MODEL_LABEL}}
spec:
  replicas: {{PREFILL_REPLICAS}}
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: vllm-pd-prefill
  template:
    metadata:
      labels:
        app: vllm-pd-prefill
        llm-d.ai/role: prefill
        llm-d.ai/guide: vllm-pd-internal
        llm-d.ai/model: {{MODEL_LABEL}}
    spec:
      serviceAccountName: {{GUIDE_NAME}}-sa
      terminationGracePeriodSeconds: 60
      # NIXL/RDMA 跨节点需要宿主网络
      hostNetwork: true
      dnsPolicy: ClusterFirstWithHostNet
      containers:
        - name: modelserver
          image: {{MODEL_SERVER_IMAGE}}
          imagePullPolicy: IfNotPresent
          command: ["/bin/bash", "/scripts/prefill.sh"]
          env:
            - name: MODEL_PATH
              value: /models
            - name: SERVED_NAME
              value: "{{SERVED_MODEL_NAME}}"
            - name: TP_SIZE
              value: "{{TP_SIZE}}"
            - name: MAX_MODEL_LEN
              value: "{{MAX_MODEL_LEN}}"
            - name: GPU_MEM_UTIL
              value: "{{GPU_MEM_UTIL}}"
            - name: VLLM_PORT
              value: "{{VLLM_PORT}}"
            - name: PYTHONFAULTHANDLER
              value: "1"
            - name: VLLM_ENFORCE_STRICT_TOOL_CALLING
              value: "0"
            # NIXL side channel 必须是 Pod IP（默认 localhost，对端不可达）
            - name: VLLM_NIXL_SIDE_CHANNEL_HOST
              valueFrom:
                fieldRef:
                  fieldPath: status.podIP
            - name: VLLM_NIXL_SIDE_CHANNEL_PORT
              value: "{{NIXL_PORT}}"
          ports:
            - name: modelserver
              containerPort: 8000
              protocol: TCP
          resources:
            requests:
              cpu: "8"
              memory: 32Gi
              metax-tech.com/gpu: "{{TP_SIZE}}"
              {{RDMA_RESOURCE}}: "{{RDMA_COUNT}}"
            limits:
              cpu: "160"
              memory: 1000Gi
              metax-tech.com/gpu: "{{TP_SIZE}}"
              {{RDMA_RESOURCE}}: "{{RDMA_COUNT}}"
          volumeMounts:
            - name: model-data
              mountPath: /models
              readOnly: true
            - name: scripts
              mountPath: /scripts
              readOnly: true
            - name: dshm
              mountPath: /dev/shm
          readinessProbe:
            httpGet:
              path: /health
              port: modelserver
            initialDelaySeconds: 60
            periodSeconds: 15
            timeoutSeconds: 5
            failureThreshold: 240
      nodeSelector:
        metax-tech.com/gpu.product: {{METAX_PRODUCT}}
{{NODE_SELECTOR_EXTRA_RAW}}
      volumes:
        - name: model-data
          hostPath:
            path: {{MODEL_HOST_PATH}}
            type: Directory
        - name: scripts
          configMap:
            name: vllm-pd-scripts
            defaultMode: 493
        - name: dshm
          emptyDir:
            medium: Memory
            sizeLimit: 8Gi
