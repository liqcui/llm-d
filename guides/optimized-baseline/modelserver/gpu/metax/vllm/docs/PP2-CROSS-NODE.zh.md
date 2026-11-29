# 跨节点 PP2 部署记录（llm-d v1.0.0 + vLLM 0.30.0）

> 场景：`scenarios/multi-node/` · 命名空间 `llmd-system` · release `quickstart-mn`
> 实测时间：2026-11-29

---

## 1. 目标与拓扑

**目标**：vLLM 跨 2 个节点做流水并行（TP8 节点内 + PP2 跨节点），llm-d EPP v1.0.0
只对 leader 选路，对外提供 OpenAI 兼容 API。

```
Client → Service quickstart-mn-epp:80 (10.233.8.246)
        → Envoy sidecar → EPP v1.0.0（InferencePool 只选 worker-index=0）
        → leader Pod（worker02, hostNetwork 10.66.3.40:8000, PP0）
             │  PP2 / NCCL(MCCL) over RoCE
             ▼
        worker Pod（worker01, hostNetwork 10.66.3.39, PP1, --headless）
```

| 组件 | 配置 |
|---|---|
| 工作负载 | `LeaderWorkerSet` `quickstart-mn-vllm`，`size=2`，`replicas=1` |
| 并行 | `--tensor-parallel-size 8 --pipeline-parallel-size 2 --nnodes 2` |
| 网络 | **`hostNetwork: true` + `dnsPolicy: ClusterFirstWithHostNet`**（必须） |
| RDMA | 每 Pod `rdma/roce_shared_devices: 2` |
| 模型 | 共享 CephFS `/mnt/cephfs/models/DeepSeek-V4-Flash-0731-W8A8`（286.5 GB） |
| 镜像 | `registry.cubestack.io:5000/suanova/vllm-metax:0.30.0-maca.ai3.9.0.1010-…` |
| EPP | `llm-d-router-endpoint-picker:v1.0.0`（chart `v1.0.0`） |
| 端口 | vLLM 8000；InferencePool `targetPorts: [8000]` |

InferencePool（v1.0.0 实测）：

```yaml
spec:
  appProtocol: http
  endpointPickerRef: {kind: Service, name: quickstart-mn-epp, port: {number: 9002}, failureMode: FailOpen}
  selector:
    matchLabels:
      llm-d.ai/guide: vllm-multinode
      leaderworkerset.sigs.k8s.io/worker-index: "0"   # 只选 leader
  targetPorts:
    - number: 8000
```

## 2. 部署

```bash
cd guides/optimized-baseline/modelserver/gpu/metax/vllm/scenarios/multi-node
cp site-config.env.example site-config.env
vi site-config.env          # 镜像/模型路径/TP/PP 等
./deploy.sh                 # CRD → ns → router(v1.0.0) → LWS
```

## 3. 启动过程与关键日志

1. **调度**：LWS 创建 leader 与 worker，各请求 8 卡 + 2 RDMA 设备，
   资源约束使两 Pod 分落 worker02 / worker01。
2. **镜像**：两节点均需缓存 vllm-metax 0.30.0（13.5 GB 压缩）；首发节点拉取约 4–5 分钟。
3. **PP 初始化**（leader 日志）：

```text
(Worker pid=1021) INFO ... world_size=16 rank=0 local_rank=0
  distributed_init_method=tcp://quickstart-mn-vllm-0.quickstart-mn-vllm.llmd-system:29501 backend=nccl
(Worker_PP1_TP1 pid=738) INFO ... Hidden layers were unevenly partitioned: [22,21].
```

4. **权重加载**（两阶段并行，从 CephFS 读 286 GB）：

```text
(Worker_PP0_TP0 pid=1021) Loading safetensors checkpoint shards: 36% Completed | 17/47 [06:24<11:17, 22.57s/it]
(Worker_PP1_TP4 pid=741) INFO ... Model loading took 17.25 GiB memory and 69.274019 seconds
```

5. **JIT warmup**：TileLang 编译（约 10–15 分钟）：

```text
(Worker_PP0_TP0 pid=1021) INFO ... [kernel_warmup.py:172] JIT kernel warmup starting.
```

6. **Ready**：leader `1/1`，EPP 开始抓取 `/metrics`：

```text
(APIServer pid=1) INFO:  10.66.3.39:15290 - "GET /metrics HTTP/1.1" 200 OK
```

7. **EPP v1.0 请求日志**（新格式：`severity_text` / `body` / `eppRequestID`）：

```json
{"severity_text":"DEBUG","caller":"handlers/server.go:551","body":"EPP received request",
 "service.name":"llm-d-epp","x-request-id":"2da8f6fa-…","eppRequestID":"70869d1d-…"}
```json
{"severity_text":"DEBUG","caller":"handlers/server.go:882","body":"EPP sent request body response(s) to proxy",
 "x-request-id":"2da8f6fa-…","modelName":"deepseek-v4-flash","targetModelName":"deepseek-v4-flash"}
```

## 4. 验证结果

```bash
IP=$(kubectl get svc quickstart-mn-epp -n llmd-system -o jsonpath='{.spec.clusterIP}')
# POST http://$IP/v1/completions
```

```json
{"id":"cmpl-595a4ad4-…","model":"deepseek-v4-flash",
 "choices":[{"text":" Then, ask the user: …","finish_reason":"length",
             "token_ids":[5715,14,2997,…],"prompt_token_ids":[63006,44388,295,834,10175,16]}],
 "usage":{"prompt_tokens":6,"completion_tokens":16,"total_tokens":22},
 "system_fingerprint":"vllm-0.30.0-tp8-pp2-95a2ea7b"}
```

`system_fingerprint` 中的 **tp8-pp2** 确认 TP8 + PP2 跨节点生效。

## 5. 故障与修复：MCCL / NCCL 跨节点失败

### 现象（首次部署，overlay 网络）

```text
RuntimeError: NCCL error: internal error
MCCL WARN [Proxy Service 0] Failed to execute operation Connect from rank 0, retcode 2
MCCL WARN socketProgress: Connection closed by remote peer
  quickstart-mn-vllm-0.quickstart-mn-vllm.llmd-system.svc.cluster.local<52885>
Exception: WorkerProc initialization failed due to an exception in a background process.
```

### 根因

Pod 使用 Multus overlay 网络（10.233.x），容器内没有宿主 RoCE 接口；
MetaX MCCL 在建立跨节点 RDMA 连接时失败（TCP bootstrap 可达，RDMA 数据面不可用）。

### 修复

在 LWS 的 Pod 模板中启用宿主网络，并同时申请 RDMA 共享设备：

```yaml
spec:
  hostNetwork: true
  dnsPolicy: ClusterFirstWithHostNet
  containers:
    - resources:
        requests/limits:
          rdma/roce_shared_devices: "2"
```

修复后权重加载、JIT warmup、PP2 通信全程无 NCCL 错误。

> 同样的修复已应用到 PD 场景的 prefill/decode Pod。

## 6. 运维命令

```bash
kubectl -n llmd-system get lws quickstart-mn-vllm
kubectl -n llmd-system get pods -o wide
kubectl -n llmd-system logs quickstart-mn-vllm-0 -f            # leader / PP0
kubectl -n llmd-system logs quickstart-mn-vllm-0-1 -f          # worker / PP1（headless）
kubectl -n llmd-system logs deploy/quickstart-mn-epp -c epp -f # EPP v1.0

# 卸载
cd scenarios/multi-node && ./deploy.sh uninstall
```

## 7. 注意事项

- **端口**：hostNetwork 下 vLLM 直接占用节点 8000；同节点不能并行部署第二个实例。
- **leader 漂移**：LWS group 重建后 leader 可能换节点，EPP 通过 Pod watch 自动更新，
  无需像 sglang hostNetwork router 那样手工改地址。
- **启动时间**：286.5 GB 权重 + TileLang JIT，首次约 25–30 分钟到 Ready；
  readiness 允许 240×15s。
- **DeepSelect 告警**：`Failed to import the vllm._deepselect_C: libcudart.so.13` 非致命，
  仅该优化不可用。
- **层划分**：PP2 自动划分为 [22,21] 层（`VLLM_PP_LAYER_PARTITION` 可覆盖）。
