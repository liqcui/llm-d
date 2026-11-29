#!/usr/bin/env bash
# =============================================================================
# 有网侧：导出离线镜像 tar（本仓库离线包中已附现成 tar，此脚本用于复现/更新）
#
# 需要: skopeo；可达 harbor.isuanova.com（vllm-metax）与集群 registry。
# 说明:
#   - EPP 镜像原始来源 ghcr.io/llm-d/llm-d-router-endpoint-picker:v1.0.0；
#     本环境先经 m.daocloud.io 代理灌入集群 registry 后再导出。
#   - Envoy 上游 chart 默认 docker.io/envoyproxy/envoy:distroless-v1.33.2；
#     本环境使用 registry 中已有的 distroless-v1.39.5（平台同源，兼容）。
#   - docker-archive 的引用写成 registry.cubestack.io:5000/...，
#     离线侧 load-images.sh 按同一路径推入 registry。
# =============================================================================
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMG="$DIR/images"
mkdir -p "$IMG"

SRC_REGISTRY="${SRC_REGISTRY:-10.66.3.39:31148}"
VLLM_TAG="0.30.0-maca.ai3.9.0.1010-torch2.10-py312-ubuntu24.04-amd64"
REF_BASE="registry.cubestack.io:5000"

echo "== vllm-metax（新推理镜像：先 docker pull cr.metax-tech.com 并用 ctr 推入集群 registry）"
skopeo copy --src-tls-verify=false \
  "docker://$SRC_REGISTRY/suanova/vllm-metax:$VLLM_TAG" \
  "docker-archive:$IMG/vllm-metax_${VLLM_TAG}.tar:$REF_BASE/suanova/vllm-metax:$VLLM_TAG"

echo "== EPP（集群 registry 中已导入）"
skopeo copy --src-tls-verify=false \
  "docker://$SRC_REGISTRY/mirrors/ghcr.io/llm-d/llm-d-router-endpoint-picker:v1.0.0" \
  "docker-archive:$IMG/llm-d-router-endpoint-picker_v1.0.0.tar:$REF_BASE/mirrors/ghcr.io/llm-d/llm-d-router-endpoint-picker:v1.0.0"

echo "== Envoy（集群 registry 已有版本）"
skopeo copy --src-tls-verify=false \
  "docker://$SRC_REGISTRY/mirrors/docker.io/envoyproxy/envoy:distroless-v1.39.5" \
  "docker-archive:$IMG/envoy_distroless-v1.39.5.tar:$REF_BASE/mirrors/docker.io/envoyproxy/envoy:distroless-v1.39.5"

echo "== busybox（验证 Pod）"
skopeo copy --src-tls-verify=false \
  "docker://$SRC_REGISTRY/mirrors/docker.io/library/busybox:1.38.0" \
  "docker-archive:$IMG/busybox_1.38.0.tar:$REF_BASE/mirrors/docker.io/library/busybox:1.38.0"

echo "== 完成: $IMG"
