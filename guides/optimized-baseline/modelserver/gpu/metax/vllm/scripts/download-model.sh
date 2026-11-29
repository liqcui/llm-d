#!/usr/bin/env bash
# =============================================================================
# 下载官方 DeepSeek-V4-Flash-0731-W8A8（ModelScope，286.5 GB）到源节点 /data/vllm
#
# 背景：ModelScope 单流约 6 MB/s，且连接易断；本脚本用：
#   - ModelScope 文件列表 API 生成精确清单（含每个文件字节数）
#   - 8 路并行 wget -c（断点续传）
#   - 多轮修复：每轮结束后按清单校验，继续续传不完整文件，直到全部匹配
#
# 下载在源节点的 Pod 内后台执行（nohup），可安全断开；完成后自动输出 ALL_DONE。
#
# 用法:
#   ./download-model.sh                 # 默认 master01:/data/vllm
#   NODE=cubestack-k8s-master01 PAR=12 ./download-model.sh
#   ./download-model.sh --status        # 只看进度
# =============================================================================
set -euo pipefail

MODEL="${MODEL:-DeepSeek-V4-Flash-0731-W8A8}"
REPO="${REPO:-metax-tech/$MODEL}"
NODE="${NODE:-cubestack-k8s-master01}"
POD="${POD:-modelops-master01}"
PAR="${PAR:-8}"
ROOT="/data/vllm/$MODEL"
LOG="/data/vllm/.download-${MODEL}.log"

status() {
  kubectl exec "$POD" -- sh -c "du -sh '$ROOT' 2>/dev/null; for f in '$LOG' /data/vllm/.repair.log /data/vllm/.download.log; do [ -f \"\$f\" ] && { echo \"log: \$f\"; tail -2 \"\$f\"; break; }; done; echo '---'; pgrep -x wget | wc -l" 2>&1
}

if [[ "${1:-}" == "--status" ]]; then status; exit 0; fi

# 已在下时拒绝重复启动（避免两个下载器写同一文件）
if kubectl get pod "$POD" >/dev/null 2>&1; then
  if kubectl exec "$POD" -- pgrep -f ms-run.sh >/dev/null 2>&1; then
    echo "[ERROR] 下载已在 $POD 中运行；用 $0 --status 查看进度"; exit 1
  fi
fi

command -v jq >/dev/null || { echo "[ERROR] 需要 jq"; exit 1; }
command -v kubectl >/dev/null || { echo "[ERROR] 需要 kubectl"; exit 1; }

echo "== 1/4 获取 ModelScope 文件清单 =="
API="https://www.modelscope.cn/api/v1/models/$REPO/repo/files?Revision=master&Root="
curl -sS -m 60 "$API" | jq -r '.Data.Files[] | select(.Type=="blob") | [.Name, .Size] | @tsv' > "/tmp/ms-files-$MODEL.tsv"
awk -F'\t' '{s+=$2; n++} END {printf "   %d 个文件, %.1f GB\n", n, s/1073741824}' "/tmp/ms-files-$MODEL.tsv"

echo "== 2/4 确保源节点 Pod（hostPath /data） =="
cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: $POD
spec:
  nodeName: $NODE
  restartPolicy: Never
  containers:
    - name: dl
      image: harbor.isuanova.com/mirrors/docker.io/library/nginx:1.30.6-alpine
      imagePullPolicy: IfNotPresent
      command: ["sh", "-c", "sleep 86400"]
      volumeMounts:
        - {name: data, mountPath: /data}
  volumes:
    - name: data
      hostPath: {path: /data, type: Directory}
EOF
kubectl wait --for=condition=Ready "pod/$POD" --timeout=120s >/dev/null

echo "== 3/4 注入清单与下载脚本 =="
kubectl cp "/tmp/ms-files-$MODEL.tsv" "$POD:/tmp/ms-files.tsv"
kubectl exec "$POD" -- sh -c "mkdir -p '$ROOT'"
cat > /tmp/ms-run.sh <<'INNER'
#!/bin/sh
MODEL="$1"; BASE="https://www.modelscope.cn/models/metax-tech/$MODEL/resolve/master"
ROOT="/data/vllm/$MODEL"; LIST="/tmp/ms-files.tsv"; PAR="${PAR:-8}"
cd "$ROOT" || exit 1
awk -F'\t' '{printf "%d\t%s\t%s\n", NR, $1, $2}' "$LIST" > /tmp/ms-index.tsv
worker() {
  w="$1"
  while IFS="$(printf '\t')" read -r idx name size; do
    [ -z "$name" ] && continue
    [ $((idx % PAR)) -ne "$w" ] && continue
    cur=0; [ -f "$name" ] && cur=$(wc -c < "$name" 2>/dev/null || echo 0)
    [ "$cur" = "$size" ] && continue
    wget -c -T 120 -t 3 -O "$name" "$BASE/$name" || true
  done < /tmp/ms-index.tsv
}
for round in $(seq 1 20); do
  echo "=== round $round $(date) ==="
  i=0; while [ "$i" -lt "$PAR" ]; do worker "$i" & i=$((i+1)); done; wait
  bad=0
  while IFS="$(printf '\t')" read -r name size; do
    cur=0; [ -f "$name" ] && cur=$(wc -c < "$name" 2>/dev/null || echo 0)
    [ "$cur" = "$size" ] || bad=$((bad+1))
  done < "$LIST"
  echo "round $round done, mismatched=$bad $(date)"
  [ "$bad" = "0" ] && { echo ALL_DONE; exit 0; }
done
echo INCOMPLETE
INNER
kubectl cp /tmp/ms-run.sh "$POD:/tmp/ms-run.sh"

echo "== 4/4 后台启动下载（日志 $LOG） =="
kubectl exec "$POD" -- sh -c "nohup sh /tmp/ms-run.sh '$MODEL' > '$LOG' 2>&1 & echo started"
echo
echo "查看进度: $0 --status"
echo "完成后复制到共享 CephFS: ./copy-model.sh $MODEL"
