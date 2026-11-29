# 跨节点分布式：LeaderWorkerSet size=2（leader + 1 worker），每节点 TP8、跨节点 PP2。
# 仅 leader（worker-index=0）监听 API；EPP 的 InferencePool 只选 leader。
apiVersion: leaderworkerset.x-k8s.io/v1
kind: LeaderWorkerSet
metadata:
  name: {{GUIDE_NAME}}-vllm
  namespace: {{NAMESPACE}}
  labels:
    llm-d.ai/guide: vllm-multinode
spec:
  replicas: {{REPLICAS}}
  startupPolicy: LeaderCreated
  leaderWorkerTemplate:
    size: {{LWS_SIZE}}
    restartPolicy: RecreateGroupOnPodRestart
    workerTemplate:
      metadata:
        labels:
          llm-d.ai/role: decode
          llm-d.ai/guide: vllm-multinode
          llm-d.ai/model: {{MODEL_LABEL}}
      spec:
        serviceAccountName: {{GUIDE_NAME}}-sa
        terminationGracePeriodSeconds: 60
        # 跨节点 RoCE/MCCL 需要宿主网络与宿主 RDMA 接口
        hostNetwork: true
        dnsPolicy: ClusterFirstWithHostNet
        containers:
          - name: modelserver
            image: {{MODEL_SERVER_IMAGE}}
            imagePullPolicy: IfNotPresent
            command: ["/bin/bash", "/scripts/start.sh"]
            env:
              - name: MODEL_PATH
                value: /models
              - name: SERVED_NAME
                value: "{{SERVED_MODEL_NAME}}"
              - name: TP_SIZE
                value: "{{TP_SIZE}}"
              - name: PP_SIZE
                value: "{{PP_SIZE}}"
              - name: NNODES
                value: "{{NNODES}}"
              - name: MAX_MODEL_LEN
                value: "{{MAX_MODEL_LEN}}"
              - name: MAX_NUM_BATCHED_TOKENS
                value: "{{MAX_NUM_BATCHED_TOKENS}}"
              - name: BLOCK_SIZE
                value: "{{BLOCK_SIZE}}"
              - name: VLLM_PORT
                value: "{{VLLM_PORT}}"
              - name: GPU_MEM_UTIL
                value: "{{GPU_MEM_UTIL}}"
              - name: PYTHONFAULTHANDLER
                value: "1"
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
              exec:
                command:
                  - /bin/bash
                  - -c
                  - if [ "${LWS_WORKER_INDEX:-0}" = "0" ]; then curl -sf http://127.0.0.1:{{VLLM_PORT}}/health; else pgrep -f "vllm serve" > /dev/null; fi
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
              name: vllm-multinode-entrypoint
              defaultMode: 493
          - name: dshm
            emptyDir:
              medium: Memory
              sizeLimit: 8Gi
