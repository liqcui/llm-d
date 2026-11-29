#!/bin/bash
# PD 分离的 Decode 侧：面向客户端生成，按 kv_transfer_params 从 prefill 拉取 KV。
set -x
export PYTHONFAULTHANDLER=1

exec /opt/conda/bin/vllm serve "${MODEL_PATH}" \
  --served-model-name "${SERVED_NAME}" \
  --tokenizer-mode deepseek_v4 \
  --tensor-parallel-size "${TP_SIZE}" \
  --distributed-executor-backend mp \
  --max-model-len "${MAX_MODEL_LEN}" \
  --gpu-memory-utilization "${GPU_MEM_UTIL}" \
  --port "${VLLM_PORT}" \
  --kv-transfer-config '{"kv_connector":"NixlConnector","kv_role":"kv_consumer"}' \
  --enable-auto-tool-choice \
  --tool-call-parser deepseek_v4 \
  --reasoning-parser deepseek_v4
