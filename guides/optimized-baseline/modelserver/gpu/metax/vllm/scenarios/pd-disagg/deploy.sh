#!/usr/bin/env bash
# =============================================================================
# 场景 B：vLLM PD 分离（Prefill TP8 + Decode TP8 + CPU PD Proxy）
#
# 用法:
#   ./deploy.sh              # 部署（CRD → ns → router → prefill/decode/proxy）
#   ./deploy.sh uninstall    # 卸载
#   DELETE_NAMESPACE=1 DELETE_CRD=1 ./deploy.sh uninstall
#
# 前置：模型在共享 CephFS；两台 GPU 节点各 8 卡空闲；RDMA 可用。
# 注意：与单机基线 / 跨节点场景互斥（本场景占 2×8 卡）。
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
  echo "== 卸载场景 B（namespace=$NAMESPACE, release=$GUIDE_NAME） =="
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

echo "== 3/4 llm-d router（release=$GUIDE_NAME，只选 PD Proxy） =="
helm upgrade --install "$GUIDE_NAME" "$CHART" -n "$NAMESPACE" \
  -f "$REPO_ROOT/guides/recipes/router/base.values.yaml" \
  -f "$REPO_ROOT/guides/optimized-baseline/router/optimized-baseline.values.yaml" \
  -f "$DIR/router/values-pd.values.yaml"

echo "== 4/4 PD 工作负载（prefill $PREFILL_REPLICAS + decode $DECODE_REPLICAS + proxy 1） =="
kubectl apply -k "$DIR/_rendered/base"

cat <<EOF

== 已提交。检查:
   kubectl -n $NAMESPACE get pods -o wide -w
   kubectl -n $NAMESPACE logs deploy/${GUIDE_NAME}-prefill -f
   kubectl -n $NAMESPACE logs deploy/${GUIDE_NAME}-decode -f
   kubectl -n $NAMESPACE logs deploy/${GUIDE_NAME}-proxy -f

== 验证:
   IP=\$(kubectl get svc ${GUIDE_NAME}-epp -n $NAMESPACE -o jsonpath='{.spec.clusterIP}')
   kubectl run curl-debug --rm -it --restart=Never \\
     --image=registry.cubestack.io:5000/mirrors/docker.io/library/busybox:1.38.0 \\
     --namespace=$NAMESPACE --env="IP=\$IP" -- /bin/sh
   # 容器内:
   wget -qO- --header 'Content-Type: application/json' \\
     --post-data '{"model":"$SERVED_MODEL_NAME","prompt":"Hello","max_tokens":16}' \\
     "http://\$IP/v1/completions"

== 卸载:
   ./deploy.sh uninstall
EOF
