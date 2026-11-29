# MetaX vLLM 模型服务 — DeepSeek-V4-Flash-0731-W8A8（单机 TP8）
#
# 模型：官方 metax-tech/DeepSeek-V4-Flash-0731-W8A8（286.5 GB，deepseek_v4，
#       43 层 / 256 experts），单机 8×MXC550 64GB 可承载（8×64×0.85=435GB，
#       权重 286GB + KV 余量）。
# 参数：对齐沐曦官方文档（-tp 8 -pp 1，端口 25535，FULL_AND_PIECEWISE 等）。
#
# llm-d EPP 通过 InferencePool 的 matchLabels(llm-d.ai/guide=optimized-baseline)
# 直接发现本 Deployment 的 Pod。
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{GUIDE_NAME}}-metax-vllm
  namespace: {{NAMESPACE}}
  labels:
    llm-d.ai/role: decode
    llm-d.ai/guide: optimized-baseline
    llm-d.ai/model: {{MODEL_LABEL}}
spec:
  replicas: {{REPLICAS}}
  strategy:
    type: Recreate
  selector:
    matchLabels:
      llm-d.ai/role: decode
      llm-d.ai/guide: optimized-baseline
  template:
    metadata:
      labels:
        llm-d.ai/role: decode
        llm-d.ai/guide: optimized-baseline
        llm-d.ai/model: {{MODEL_LABEL}}
    spec:
      serviceAccountName: {{GUIDE_NAME}}-metax-vllm
      terminationGracePeriodSeconds: 60
      containers:
        - name: modelserver
          image: {{MODEL_SERVER_IMAGE}}
          imagePullPolicy: IfNotPresent
          command: ["/opt/conda/bin/vllm", "serve", "/models"]
          args:
            - "--served-model-name={{SERVED_MODEL_NAME}}"
            - "--tensor-parallel-size={{TP_SIZE}}"
            - "--pipeline-parallel-size=1"
            - "--trust-remote-code"
            - "--distributed-executor-backend=mp"
            - "--max-model-len={{MAX_MODEL_LEN}}"
            - "--no-enable-prefix-caching"
            - "--max-num-batched-tokens={{MAX_NUM_BATCHED_TOKENS}}"
            - "--dtype=bfloat16"
            - "--gpu-memory-utilization={{GPU_MEM_UTIL}}"
            - "--port={{VLLM_PORT}}"
            - "--kv-cache-dtype=bfloat16"
            - "--block-size={{BLOCK_SIZE}}"
            - "--tokenizer-mode=deepseek_v4"
            - "--tool-call-parser=deepseek_v4"
            - "--enable-auto-tool-choice"
            - "--reasoning-parser=deepseek_v4"
            - '--compilation-config={"cudagraph_mode": "FULL_AND_PIECEWISE", "custom_ops": ["all"]}'
          env:
            - name: PYTHONFAULTHANDLER
              value: "1"
            # 镜像内 xgrammar 0.1.32 缺 normalize_tool_choice（CubeStack 验证值）
            - name: VLLM_ENFORCE_STRICT_TOOL_CALLING
              value: "0"
          ports:
            - name: modelserver
              containerPort: {{VLLM_PORT}}
              protocol: TCP
          resources:
            requests:
              cpu: "8"
              memory: 32Gi
              metax-tech.com/gpu: "{{TP_SIZE}}"
            limits:
              cpu: "160"
              memory: 1000Gi
              metax-tech.com/gpu: "{{TP_SIZE}}"
          volumeMounts:
            - name: model-data
              mountPath: /models
              readOnly: true
            - name: dshm
              mountPath: /dev/shm
          # 官方容器要求 --shm-size 100gb；Pod 用 memory emptyDir 等价提供
          readinessProbe:
            httpGet:
              path: /health
              port: modelserver
            initialDelaySeconds: 60
            periodSeconds: 10
            timeoutSeconds: 5
            failureThreshold: 360
      nodeSelector:
        metax-tech.com/gpu.product: {{METAX_PRODUCT}}
{{NODE_SELECTOR_EXTRA_RAW}}
      volumes:
        - name: model-data
          hostPath:
            path: {{MODEL_HOST_PATH}}
            type: Directory
        - name: dshm
          emptyDir:
            medium: Memory
            sizeLimit: 100Gi
