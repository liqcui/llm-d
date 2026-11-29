#!/bin/bash
# LWS 跨节点启动脚本：leader(rank 0) 监听 API；worker(rank>0) 加 --headless。
# 拓扑：LWS size=2、每节点 TP=8、跨节点 PP=2、nnodes=2（CubeStack PP2 验证形态）。
set -x
export PYTHONFAULTHANDLER=1

RANK="${LWS_WORKER_INDEX:-0}"
ARGS=()
if [ "$RANK" != "0" ]; then
  ARGS+=(--headless)
fi

exec /opt/conda/bin/vllm serve "${MODEL_PATH}" \
  --served-model-name "${SERVED_NAME}" \
  --tensor-parallel-size "${TP_SIZE}" \
  --pipeline-parallel-size "${PP_SIZE}" \
  --nnodes "${NNODES}" \
  --node-rank "${RANK}" \
  --master-addr "${LWS_LEADER_ADDRESS:-127.0.0.1}" \
  --trust-remote-code \
  --distributed-executor-backend mp \
  --max-model-len "${MAX_MODEL_LEN}" \
  --no-enable-prefix-caching \
  --max-num-batched-tokens "${MAX_NUM_BATCHED_TOKENS}" \
  --dtype bfloat16 \
  --gpu-memory-utilization "${GPU_MEM_UTIL}" \
  --port "${VLLM_PORT}" \
  --kv-cache-dtype bfloat16 \
  --block-size "${BLOCK_SIZE}" \
  --tokenizer-mode deepseek_v4 \
  --tool-call-parser deepseek_v4 \
  --enable-auto-tool-choice \
  --reasoning-parser deepseek_v4 \
  "${ARGS[@]}"
