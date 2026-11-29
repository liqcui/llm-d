# 场景 A：vLLM 跨节点分布式部署（LWS，TP8 + PP2）

## 拓扑

```
Client → Service <release>-epp:80 → Envoy → EPP
                                      │ 只选 leader（worker-index=0）
                                      ▼
                        LeaderWorkerSet <release>-vllm (size=2)
                        ├─ Pod0 (leader, rank0)：vLLM API :8000
                        └─ Pod1 (worker, rank1)：--headless，参与 PP2
                        每 Pod 8×MXC550，TP=8（节点内）/ PP=2（跨节点）
```

- 工作负载：`LeaderWorkerSet`（sigs.k8s.io/lws），`size=2`、`replicas=1`
- 并行：`--tensor-parallel-size 8 --pipeline-parallel-size 2 --nnodes 2`
- RDMA：每 Pod `rdma/roce_shared_devices: 2`
- 模型：共享 CephFS `MODEL_HOST_PATH`（hostPath 挂载 `/models`）
- EPP：InferencePool selector 为 `llm-d.ai/guide=vllm-multinode` +
  `leaderworkerset.sigs.k8s.io/worker-index=0`（只选 leader）

## 前置

- 两台 GPU 节点各 8 卡空闲（本场景会占满 2×8 = 16 卡）
- 模型已就位于 `MODEL_HOST_PATH`
- 与单机基线 / PD 场景互斥；切换前先卸载旧场景

## 部署 / 卸载

```bash
cd guides/optimized-baseline/modelserver/gpu/metax/vllm/scenarios/multi-node
cp site-config.env.example site-config.env
vi site-config.env         # 确认镜像 tag、模型路径、TP/PP

./deploy.sh                # 部署
./deploy.sh uninstall      # 卸载（保留 ns/CRD）
DELETE_NAMESPACE=1 DELETE_CRD=1 ./deploy.sh uninstall
```

## 验证

```bash
kubectl -n llmd-system get lws
kubectl -n llmd-system get pods -o wide
IP=$(kubectl get svc quickstart-mn-epp -n llmd-system -o jsonpath='{.spec.clusterIP}')
kubectl run curl-debug --rm -it --restart=Never \
  --image=registry.cubestack.io:5000/mirrors/docker.io/library/busybox:1.38.0 \
  --namespace=llmd-system --env="IP=$IP" -- /bin/sh
# 容器内:
wget -qO- --header 'Content-Type: application/json' \
  --post-data '{"model":"deepseek-v4-flash","prompt":"Hello","max_tokens":8}' \
  "http://$IP/v1/completions"
```

## 实测部署记录

本场景已在当前集群实测通过（llm-d **v1.0.0** + vLLM-MetaX **0.30.0**）：

- leader（PP0）落在 worker02 `10.66.3.40:8000`，worker（PP1）落在 worker01 `10.66.3.39`
- 两 Pod 均 `1/1 Ready`；端到端 `system_fingerprint: vllm-0.30.0-tp8-pp2`
- 关键前提：**`hostNetwork: true` + `ClusterFirstWithHostNet`**（RoCE/MCCL 跨节点），
  以及 `rdma/roce_shared_devices: 2`
- 首次启动约 25–30 分钟（286.5 GB 权重 + TileLang JIT）
- 详细过程、日志与故障修复见
  [docs/PP2-CROSS-NODE.zh.md](../../docs/PP2-CROSS-NODE.zh.md)

## 说明

- PP2 下不使用 `FULL_AND_PIECEWISE`（vLLM 全量 CUDA Graph 不支持流水并行），
  启动脚本未传 `--compilation-config`，保持默认 PIECEWISE。
- 只有 leader 暴露 API；headless worker 不监听 8000。
- Pod 重建（LWS group 重启）后 leader 可能换节点，EPP 通过 Pod watch 自动更新，
  无需手工改地址（这与 sglang hostNetwork router 不同）。
- 新镜像默认 `0.30.0-maca.ai3.9.0.1010`；如镜像尚未导入 registry，先执行
  `../../scripts/import-image.sh`。
