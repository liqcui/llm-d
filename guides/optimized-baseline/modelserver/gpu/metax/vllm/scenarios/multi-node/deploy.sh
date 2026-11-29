#!/usr/bin/env bash
# =============================================================================
# 场景 A：vLLM 跨节点分布式（LWS size=2，TP8 + PP2）
#
# 用法:
#   ./deploy.sh              # 部署（CRD → ns → router → LWS）
#   ./deploy.sh uninstall    # 卸载
#   DELETE_NAMESPACE=1 DELETE_CRD=1 ./deploy.sh uninstall
#
# 前置：模型已在共享 CephFS 的 MODEL_HOST_PATH；两台 GPU 节点各 8 卡空闲。
# 注意：与单机基线 / PD 场景互斥（都会占满 2 台节点 × 8 卡）。
# =============================================================================
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VLLM_ROOT="$(cd "$DIR/../.." && pwd)"
REPO_ROOT="$(cd "$DIR/../../../../../../../../" && pwd)"
CHART="${CHART:-$VLLM_ROOT/offline/charts/llm-d-router-standalone-v0.9.0.tgz}"

MODE="${1:-deploy}"
case "$MODE" in
  deploy) ;;
  uninstall|--uninstall|-u) MODE=uninstall ;;
  *) echo "用法: $0 [deploy|uninstall]" >&2; exit 2 ;;
esac

cd "$DIR"
if [[ ! -f site-config.env ]]; then
  echo "[ERROR] 缺 site-config.env：cp site-config.env.example site-config.env 并填写" >&2
  exit 1
fi

python3 "$VLLM_ROOT/render.py" "$DIR"
# shellcheck disable=SC1091
source "$DIR/_rendered/env.sh"

if [[ "$MODE" == "uninstall" ]]; then
  echo "== 卸载场景 A（namespace=$NAMESPACE, release=$GUIDE_NAME） =="
  if helm status "$GUIDE_NAME" -n "$NAMESPACE" >/dev/null 2>&1; then
    helm uninstall "$GUIDE_NAME" -n "$NAMESPACE"
  else
    echo "   (helm release 不存在，跳过)"
  fi
  kubectl delete inferencepool "$GUIDE_NAME" -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
  kubectl delete -k "$DIR/_rendered/base" --ignore-not-found 2>/dev/null || true
  if [[ "${DELETE_CRD:-0}" == "1" ]]; then
    kubectl delete -f "$VLLM_ROOT/crds/v1-manifests.yaml" --ignore-not-found
  fi
  if [[ "${DELETE_NAMESPACE:-0}" == "1" ]]; then
    kubectl delete namespace "$NAMESPACE" --ignore-not-found
  fi
  echo "== 卸载完成"
  exit 0
fi

echo "== 1/4 GAIE v1.5.0 CRD =="
kubectl apply -f "$VLLM_ROOT/crds/v1-manifests.yaml"
kubectl wait --for=condition=Established \
  crd/inferencepools.inference.networking.k8s.io --timeout=60s

echo "== 2/4 命名空间 $NAMESPACE =="
kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

echo "== 3/4 llm-d router（release=$GUIDE_NAME，只选 LWS leader） =="
helm upgrade --install "$GUIDE_NAME" "$CHART" -n "$NAMESPACE" \
  -f "$REPO_ROOT/guides/recipes/router/base.values.yaml" \
  -f "$REPO_ROOT/guides/optimized-baseline/router/optimized-baseline.values.yaml" \
  -f "$DIR/router/values-multinode.values.yaml"

echo "== 4/4 跨节点 LWS（size=$LWS_SIZE, TP=$TP_SIZE, PP=$PP_SIZE） =="
kubectl apply -k "$DIR/_rendered/base"

cat <<EOF

== 已提交。检查:
   kubectl -n $NAMESPACE get lws
   kubectl -n $NAMESPACE get pods -o wide -w
   kubectl -n $NAMESPACE logs -l leaderworkerset.sigs.k8s.io/worker-index=0 -f

== 卸载:
   ./deploy.sh uninstall
EOF
