#!/bin/bash
# PD 分离的 Prefill 侧：只计算 prompt 的 KV，并把 block 描述符经
# kv_transfer_params 交给 decode 侧；自身输出不返回客户端。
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
  --kv-transfer-config '{"kv_connector":"NixlConnector","kv_role":"kv_producer"}' \
  --enable-auto-tool-choice \
  --tool-call-parser deepseek_v4 \
  --reasoning-parser deepseek_v4
