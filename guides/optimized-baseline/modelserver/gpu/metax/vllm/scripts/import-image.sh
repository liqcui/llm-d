#!/usr/bin/env bash
# =============================================================================
# 从本机 docker daemon 导入新推理镜像：
#   1) 保存 docker-archive 到 offline/images/（离线物料）
#   2) 推送到集群内 registry（registry.cubestack.io:5000/suanova/vllm-metax:<tag>）
#
# 用法:
#   ./import-image.sh [SRC_IMAGE] [TAG]
#   ./import-image.sh cr.metax-tech.com/public-ai-release/maca/vllm-metax:0.30.0-... 0.30.0-...
#
# 前置: 镜像已在 docker daemon（docker images | grep vllm-metax）、skopeo 可用。
# =============================================================================
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${1:-cr.metax-tech.com/public-ai-release/maca/vllm-metax:0.30.0-maca.ai3.9.0.1010-torch2.10-py312-ubuntu24.04-amd64}"
TAG="${2:-${SRC##*:}}"
PUSH_REGISTRY="${PUSH_REGISTRY:-10.66.3.39:31148}"
REPO="${REPO:-suanova/vllm-metax}"
REF_BASE="registry.cubestack.io:5000"
OUT="${OUT:-$DIR/../offline/images/vllm-metax_${TAG}.tar}"

command -v skopeo >/dev/null || { echo "[ERROR] 需要 skopeo"; exit 1; }
sudo docker image inspect "$SRC" >/dev/null 2>&1 || {
  echo "[ERROR] 本机 docker daemon 中没有镜像: $SRC"; exit 1; }

mkdir -p "$(dirname "$OUT")"
if [[ ! -s "$OUT" ]]; then
  echo "== 1/2 docker save -> $OUT"
  # 打上 registry 引用后再 save，使 tar 内嵌离线引用
  sudo docker tag "$SRC" "$REF_BASE/$REPO:$TAG"
  sudo docker save -o "$OUT" "$REF_BASE/$REPO:$TAG"
else
  echo "== 1/2 tar 已存在，跳过: $OUT"
fi

echo "== 2/2 推送到 registry: $PUSH_REGISTRY/$REPO:$TAG"
sudo skopeo copy --dest-tls-verify=false --dest-no-creds \
  "docker-archive:$OUT" "docker://$PUSH_REGISTRY/$REPO:$TAG"

ls -lh "$OUT"
echo "== 完成。镜像引用: $REF_BASE/$REPO:$TAG"
