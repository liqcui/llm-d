#!/usr/bin/env bash
# =============================================================================
# 把模型目录从 SRC_NODE:/data 复制到共享 CephFS /mnt/cephfs/models/
#
# 本集群 /mnt/cephfs/models 是 CephFS（mon 10.66.3.21-23），所有节点可见，
# 因此只需复制一次，无需逐节点分发。
#
# 用法:
#   ./copy-model.sh                                        # 0731 -> 共享 CephFS
#   FORCE=1 ./copy-model.sh                                # 目标已存在时删除重拷
#   MODEL_NAME=DeepSeek-V4-Flash-DSpark-W8A ./copy-model.sh
#   SRC_NODE=cubestack-k8s-master01 ./copy-model.sh
#
# 前置：源目录完整（有 config.json，且无 *.incomplete）。
# 复制在 Pod 内以 cp -a 本地完成（源 /data 与 CephFS 都挂在该 Pod）。
# =============================================================================
set -euo pipefail

MODEL_NAME="${1:-DeepSeek-V4-Flash-0731-W8A8}"
SRC_NODE="${SRC_NODE:-cubestack-k8s-master01}"
IMAGE="${IMAGE:-harbor.isuanova.com/mirrors/docker.io/library/nginx:1.30.6-alpine}"
FORCE="${FORCE:-0}"
KEEP="${KEEP:-0}"
POD="model-copy-${SRC_NODE//[^a-z0-9]/-}"
SRC="/data/$MODEL_NAME"
DST="/mnt/cephfs/models/$MODEL_NAME"
LOG="/mnt/cephfs/models/.copy-${MODEL_NAME}.log"

log() { echo "[$(date +%H:%M:%S)] $*"; }

cleanup() {
  if [[ "$KEEP" != "1" ]]; then
    kubectl delete pod "$POD" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: $POD
spec:
  nodeName: $SRC_NODE
  restartPolicy: Never
  containers:
    - name: copy
      image: $IMAGE
      imagePullPolicy: IfNotPresent
      command: ["sh", "-c", "sleep 86400"]
      volumeMounts:
        - {name: data, mountPath: /data}
        - {name: cephfs, mountPath: /mnt/cephfs}
  volumes:
    - name: data
      hostPath: {path: /data, type: Directory}
    - name: cephfs
      hostPath: {path: /mnt/cephfs, type: Directory}
EOF
kubectl wait --for=condition=Ready "pod/$POD" --timeout=120s >/dev/null

# 源路径：优先 /data/vllm/<model>（download-model.sh 的落点），否则 /data/<model>
SRC="/data/vllm/$MODEL_NAME"
if ! kubectl exec "$POD" -- sh -c "test -d '$SRC'" >/dev/null 2>&1; then
  SRC="/data/$MODEL_NAME"
fi
log "源: $SRC_NODE:$SRC"
log "目标: 共享 CephFS $DST"

# ---- 完整性 / 空间检查 ----
kubectl exec "$POD" -- sh -c "test -f '$SRC/config.json'" >/dev/null || {
  log "[ERROR] 缺少 $SRC/config.json"; exit 1; }
if kubectl exec "$POD" -- sh -c "ls '$SRC'/*.incomplete" >/dev/null 2>&1; then
  log "[ERROR] 源目录仍有 *.incomplete，下载未完成："
  kubectl exec "$POD" -- sh -c "ls -lh '$SRC'/*.incomplete" || true
  exit 1
fi
SRC_KB="$(kubectl exec "$POD" -- sh -c "du -sk '$SRC' | cut -f1")"
log "源大小: $((SRC_KB/1024/1024)) GiB"

if kubectl exec "$POD" -- sh -c "test -e '$DST'" >/dev/null 2>&1; then
  if [[ "$FORCE" != "1" ]]; then
    log "[ERROR] 目标已存在 $DST（确认要覆盖请 FORCE=1）"; exit 1
  fi
  log "FORCE=1：删除目标旧目录"
  kubectl exec "$POD" -- sh -c "rm -rf '$DST'"
fi

# 注意：CephFS 的 df 设备名很长会折行，必须用 -P（POSIX，单行）并取第 4 列
AVAIL_KB="$(kubectl exec "$POD" -- df -P -k /mnt/cephfs/models | tail -1 | awk '{print $4}')"
[[ "$AVAIL_KB" =~ ^[0-9]+$ ]] || { log "[ERROR] 无法解析 CephFS 可用空间: '$AVAIL_KB'"; exit 1; }
if (( AVAIL_KB < SRC_KB + SRC_KB/20 )); then
  log "[ERROR] CephFS 空间不足：需要约 $((SRC_KB/1024/1024)) GiB，仅剩 $((AVAIL_KB/1024/1024)) GiB"
  exit 1
fi

# ---- 后台复制（断开 kubectl exec 也不影响），轮询日志 ----
log "开始复制（cp -a，约 $((SRC_KB/1024/1024)) GiB）..."
kubectl exec "$POD" -- sh -c "
  nohup sh -c \"cp -a '$SRC' /mnt/cephfs/models/ && echo COPY_OK\" > '$LOG' 2>&1 &
" >/dev/null

for _ in $(seq 1 720); do   # 最长 3 小时
  sleep 15
  if kubectl exec "$POD" -- sh -c "grep -q COPY_OK '$LOG'" >/dev/null 2>&1; then
    log "复制完成"; break
  fi
  if ! kubectl exec "$POD" -- sh -c "pgrep -f 'cp -a' >/dev/null" >/dev/null 2>&1; then
    log "[ERROR] cp 进程已退出但未见 COPY_OK："; kubectl exec "$POD" -- cat "$LOG" || true; exit 1
  fi
  DST_KB_RAW="$(kubectl exec "$POD" -- sh -c "du -sk '$DST' 2>/dev/null | cut -f1" || true)"
  [[ -n "$DST_KB_RAW" ]] && log "进度: $((DST_KB_RAW/1024/1024)) / $((SRC_KB/1024/1024)) GiB"
done

# ---- 校验（逐文件精确字节数；du 的块分配跨文件系统不可比） ----
CHECK="$(kubectl exec "$POD" -- sh -c '
  S="'"'"'$SRC'"'"'"; D="'"'"'$DST'"'"'"
  n=0; bad=0
  for f in $(find "$S" -type f); do
    rel=${f#$S/}; n=$((n+1))
    s1=$(ls -l "$f" | awk "{print \$5}")
    s2=$(ls -l "$D/$rel" 2>/dev/null | awk "{print \$5}")
    [ "$s1" = "$s2" ] || { bad=$((bad+1)); echo "MISMATCH $rel $s1 $s2"; }
  done
  echo "CHECK_RESULT n=$n bad=$bad"
')"
echo "$CHECK" | grep -v '^CHECK_RESULT' || true
printf '%s\n' "$CHECK" | grep -q 'CHECK_RESULT' || { log "[ERROR] 校验执行失败"; exit 1; }
BAD="$(printf '%s\n' "$CHECK" | sed -n 's/.*bad=//p')"
[[ "$BAD" = "0" ]] || { log "[ERROR] 校验失败（bad=$BAD）"; exit 1; }
log "[OK] $MODEL_NAME 已就位：$DST（逐文件字节数一致）"
log "下一步：在 site-config.env 确认 MODEL_HOST_PATH=$DST，然后 ./deploy.sh"
