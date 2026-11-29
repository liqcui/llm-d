#!/usr/bin/env bash
# =============================================================================
# 离线侧：把 images/*.tar 导入集群内 registry
#
# 目标 registry 的“推送地址”默认用 NodePort（任意节点 IP:31148）；
# 清单/values 里的镜像引用是 registry.cubestack.io:5000（节点内可解析），
# 二者是同一个 registry 后端。
#
# 用法:
#   ./load-images.sh                     # 默认推送到 10.66.3.39:31148
#   PUSH_REGISTRY=10.66.3.158:31148 ./load-images.sh
# =============================================================================
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGES="$DIR/images"
PUSH_REGISTRY="${PUSH_REGISTRY:-10.66.3.39:31148}"

command -v skopeo >/dev/null || { echo "[ERROR] 需要 skopeo"; exit 1; }

# 如离线包附带 SHA256SUMS，先校验
if [[ -f "$IMAGES/SHA256SUMS" ]]; then
  echo "== 校验镜像 tar 完整性"
  ( cd "$IMAGES" && sha256sum -c SHA256SUMS ) || { echo "[ERROR] 校验失败"; exit 1; }
fi

push() {
  local tar="$1" ref="$2" transport="docker-archive"
  # 0.30.0 的 vllm tar 由 ctr 导出，为 OCI archive 格式
  case "$tar" in vllm-metax_0.30*) transport="oci-archive" ;; esac
  [[ -f "$IMAGES/$tar" ]] || { echo "[ERROR] 缺少 $IMAGES/$tar"; exit 1; }
  echo "== $tar ($transport) -> $PUSH_REGISTRY/$ref"
  skopeo copy --dest-tls-verify=false --dest-no-creds \
    "$transport:$IMAGES/$tar" "docker://$PUSH_REGISTRY/$ref"
}

VLLM_TAG="0.30.0-maca.ai3.9.0.1010-torch2.10-py312-ubuntu24.04-amd64"

push "vllm-metax_0.30.0-maca.ai3.9.0.1010-torch2.10-py312-ubuntu24.04-amd64.tar" \
     "suanova/vllm-metax:$VLLM_TAG"
push "llm-d-router-endpoint-picker_v1.0.0.tar" \
     "mirrors/ghcr.io/llm-d/llm-d-router-endpoint-picker:v1.0.0"
push "envoy_distroless-v1.39.5.tar" \
     "mirrors/docker.io/envoyproxy/envoy:distroless-v1.39.5"
push "busybox_1.38.0.tar" \
     "mirrors/docker.io/library/busybox:1.38.0"

echo "== 完成。镜像在 registry.cubestack.io:5000/<path>"
