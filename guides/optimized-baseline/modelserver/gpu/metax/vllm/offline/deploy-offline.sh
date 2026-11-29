#!/usr/bin/env bash
# =============================================================================
# 离线侧：llm-d quickstart（MetaX MXC550 + 本地模型）部署/卸载
#
# 用法:
#   ./deploy-offline.sh              # 部署（导入镜像 → CRD → router → 模型服务）
#   ./deploy-offline.sh uninstall    # 卸载
#
# 环境变量:
#   SKIP_IMAGES=1        镜像已导入时跳过导入
#   DELETE_NAMESPACE=1   卸载时连命名空间一起删（默认保留）
#   DELETE_CRD=1         卸载时连 GAIE CRD 一起删（默认保留）
#   NAMESPACE=...        默认 llmd-system
# =============================================================================
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ASSETS="$(cd "$DIR/.." && pwd)"          # vllm 资产目录（base/ router/ crds/ render.py）
CHART="${CHART:-$DIR/charts/llm-d-router-standalone-v1.0.0.tgz}"
CRD="${CRD:-$ASSETS/crds/v1-manifests.yaml}"
NAMESPACE="${NAMESPACE:-llmd-system}"
GUIDE_NAME="${GUIDE_NAME:-quickstart}"

MODE="${1:-deploy}"
case "$MODE" in
  deploy) ;;
  uninstall|--uninstall|-u) MODE=uninstall ;;
  *) echo "用法: $0 [deploy|uninstall]" >&2; exit 2 ;;
esac

[[ -f "$CHART" ]] || { echo "[ERROR] 缺少本地 chart: $CHART"; exit 1; }

if [[ "$MODE" == "uninstall" ]]; then
  echo "== 卸载 llm-d（namespace=$NAMESPACE, release=$GUIDE_NAME） =="
  if helm status "$GUIDE_NAME" -n "$NAMESPACE" >/dev/null 2>&1; then
    helm uninstall "$GUIDE_NAME" -n "$NAMESPACE"
  else
    echo "   (helm release 不存在，跳过)"
  fi
  kubectl delete inferencepool "$GUIDE_NAME" -n "$NAMESPACE" --ignore-not-found 2>/dev/null || true
  if [[ -f "$ASSETS/_rendered/base/kustomization.yaml" ]]; then
    kubectl delete -k "$ASSETS/_rendered/base" --ignore-not-found 2>/dev/null || true
  fi
  if [[ "${DELETE_CRD:-0}" == "1" ]]; then
    kubectl delete -f "$CRD" --ignore-not-found
  fi
  if [[ "${DELETE_NAMESPACE:-0}" == "1" ]]; then
    kubectl delete namespace "$NAMESPACE" --ignore-not-found
  else
    echo "== 命名空间 $NAMESPACE 保留（DELETE_NAMESPACE=1 可删除）"
  fi
  echo "== 卸载完成"
  exit 0
fi

echo "== 1/5 导入镜像（SKIP_IMAGES=1 可跳过） =="
if [[ "${SKIP_IMAGES:-0}" != "1" ]]; then
  "$DIR/load-images.sh"
fi

echo "== 2/5 应用 GAIE v1.5.0 CRD =="
kubectl apply -f "$CRD"
kubectl wait --for=condition=Established \
  crd/inferencepools.inference.networking.k8s.io --timeout=60s

echo "== 3/5 创建命名空间 $NAMESPACE =="
kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

echo "== 4/5 部署 llm-d router（本地 chart） =="
helm upgrade --install "$GUIDE_NAME" "$CHART" -n "$NAMESPACE" \
  -f "$DIR/values/base.values.yaml" \
  -f "$DIR/values/optimized-baseline.values.yaml" \
  -f "$ASSETS/router/values-mirror.values.yaml"

echo "== 5/5 部署 MetaX vLLM 模型服务（本地权重） =="
if [[ ! -f "$ASSETS/site-config.env" ]]; then
  cp "$DIR/site-config.offline.env.example" "$ASSETS/site-config.env"
  echo "[提示] 已生成 $ASSETS/site-config.env，按需修改 MODEL_HOST_PATH 等"
fi
python3 "$ASSETS/render.py"
kubectl apply -k "$ASSETS/_rendered/base"

cat <<EOF

== 完成。检查:
   kubectl -n $NAMESPACE get pods -o wide -w
   kubectl -n $NAMESPACE get inferencepool
   kubectl -n $NAMESPACE logs deploy/${GUIDE_NAME}-epp -f
   kubectl -n $NAMESPACE logs deploy/${GUIDE_NAME}-metax-vllm -f

== 验证（模型 Ready 后）:
   IP=\$(kubectl get svc ${GUIDE_NAME}-epp -n $NAMESPACE -o jsonpath='{.spec.clusterIP}')
   kubectl run curl-debug --rm -it --restart=Never \\
     --image=registry.cubestack.io:5000/mirrors/docker.io/library/busybox:1.38.0 \\
     --namespace=$NAMESPACE --env="IP=\$IP" -- /bin/sh
   # 容器内:
   wget -qO- --header 'Content-Type: application/json' \\
     --post-data '{"model":"deepseek-v4-flash","prompt":"How are you today?","max_tokens":32}' \\
     "http://\$IP/v1/completions"

== 卸载:
   ./deploy-offline.sh uninstall
   DELETE_NAMESPACE=1 DELETE_CRD=1 ./deploy-offline.sh uninstall
EOF
