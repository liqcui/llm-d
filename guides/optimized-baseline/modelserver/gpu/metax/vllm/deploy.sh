#!/usr/bin/env bash
# =============================================================================
# llm-d optimized-baseline (quickstart) — MetaX MXC550 部署/卸载脚本
#
# 用法:
#   ./deploy.sh              # 部署（CRD → namespace → router → 模型服务）
#   ./deploy.sh uninstall    # 卸载（helm uninstall + 删除模型服务）
#
# 卸载可选项（环境变量）:
#   DELETE_NAMESPACE=1   同时删除命名空间（默认保留）
#   DELETE_CRD=1         同时删除 GAIE InferencePool CRD（默认保留）
#
# 参考 https://llm-d.ai/docs/getting-started/quickstart；差异：
#   - docker.io / ghcr.io 镜像改走国内代理或集群 registry
#   - 模型服务为 MetaX vLLM + 本地权重
# ⚠ 部署前置：模型已放到共享 CephFS 的 MODEL_HOST_PATH（见 site-config.env）
# =============================================================================
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$DIR/../../../../../../" && pwd)"
CHART="${CHART:-oci://m.daocloud.io/ghcr.io/llm-d/charts/llm-d-router-standalone}"
CHART_VERSION="${CHART_VERSION:-v0.9.0}"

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

python3 render.py
# shellcheck disable=SC1091
source "$DIR/_rendered/env.sh"

if [[ "$MODE" == "uninstall" ]]; then
  echo "== 卸载 llm-d（namespace=$NAMESPACE, release=$GUIDE_NAME） =="
  if helm status "$GUIDE_NAME" -n "$NAMESPACE" >/dev/null 2>&1; then
    helm uninstall "$GUIDE_NAME" -n "$NAMESPACE"
  else
    echo "   (helm release $GUIDE_NAME 不存在，跳过)"
  fi
  # 兜底删除 chart 创建的 InferencePool（helm release 丢失时可能残留）
  kubectl delete inferencepool "$GUIDE_NAME" -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
  # 模型服务（Deployment/ConfigMap/SA）
  kubectl delete -k "$DIR/_rendered/base" --ignore-not-found 2>/dev/null || true

  if [[ "${DELETE_CRD:-0}" == "1" ]]; then
    echo "== 删除 GAIE CRD =="
    kubectl delete -f "$DIR/crds/v1-manifests.yaml" --ignore-not-found
  else
    echo "== GAIE CRD 保留（DELETE_CRD=1 可删除）"
  fi
  if [[ "${DELETE_NAMESPACE:-0}" == "1" ]]; then
    echo "== 删除命名空间 $NAMESPACE =="
    kubectl delete namespace "$NAMESPACE" --ignore-not-found
  else
    echo "== 命名空间 $NAMESPACE 保留（DELETE_NAMESPACE=1 可删除）"
  fi
  echo "== 卸载完成"
  exit 0
fi

echo "== 1/4 应用 Gateway API Inference Extension CRD (GAIE v1.5.0) =="
kubectl apply -f "$DIR/crds/v1-manifests.yaml"
kubectl wait --for=condition=Established \
  crd/inferencepools.inference.networking.k8s.io --timeout=60s

echo "== 2/4 创建命名空间 $NAMESPACE =="
kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

echo "== 3/4 部署 llm-d router（standalone，chart $CHART） =="
helm upgrade --install "$GUIDE_NAME" "$CHART" \
  --version "$CHART_VERSION" \
  -n "$NAMESPACE" \
  -f "$REPO_ROOT/guides/recipes/router/base.values.yaml" \
  -f "$REPO_ROOT/guides/optimized-baseline/router/optimized-baseline.values.yaml" \
  -f "$DIR/router/values-mirror.values.yaml"

echo "== 4/4 部署 MetaX vLLM 模型服务 =="
kubectl apply -k "$DIR/_rendered/base"

cat <<EOF

== 已提交部署。模型首启加载较慢（286.5 GB 权重，readiness 允许约 1 小时）：
   kubectl -n $NAMESPACE get pods -o wide -w
   kubectl -n $NAMESPACE logs deploy/${GUIDE_NAME}-epp -f
   kubectl -n $NAMESPACE logs deploy/${GUIDE_NAME}-metax-vllm -f

== 验证（模型 Ready 后）：
   IP=\$(kubectl get svc ${GUIDE_NAME}-epp -n $NAMESPACE -o jsonpath='{.spec.clusterIP}')
   kubectl run curl-debug --rm -it --restart=Never \\
     --image=registry.cubestack.io:5000/mirrors/docker.io/library/busybox:1.38.0 \\
     --namespace=$NAMESPACE --env="IP=\$IP" -- /bin/sh
   # 容器内执行：
   wget -qO- --header 'Content-Type: application/json' \\
     --post-data '{"model":"$SERVED_MODEL_NAME","prompt":"How are you today?","max_tokens":32}' \\
     "http://\$IP/v1/completions"

== 卸载：
   ./deploy.sh uninstall
   DELETE_NAMESPACE=1 DELETE_CRD=1 ./deploy.sh uninstall   # 连命名空间/CRD 一起删
EOF
