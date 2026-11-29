# PD 分离部署记录（llm-d v1.0.0 + vLLM 0.30.0 + NIXL）

> 场景：`scenarios/pd-disagg/` · 命名空间 `llmd-system` · release `quickstart-pd`
> 实测时间：2026-11-29

---

## 1. 拓扑与端点

```
Client → Service quickstart-pd-epp:80 (10.233.9.73)
        → Envoy → EPP v1.0.0（InferencePool 只选 PD Proxy）
        → Proxy Pod（CPU，10.233.105.250:8000）
             │ ① prefill 握手 ② decode 编排
             ▼
  ┌───────────────────────────────┴───────────────────────────────┐
  ▼                                                               ▼
Prefill（worker01, hostNetwork 10.66.3.39:8000）        Decode（worker02, hostNetwork 10.66.3.40:8000）
TP8, NIXL producer, side channel 5600                    TP8, NIXL consumer
  └──────────────── NIXL KV 拉取（RoCE）────────────────────────┘
```

| 组件 | 配置 |
|---|---|
| Prefill | Deployment `quickstart-pd-prefill`，1 Pod，TP8，`kv_role=kv_producer` |
| Decode | Deployment `quickstart-pd-decode`，1 Pod，TP8，`kv_role=kv_consumer` |
| Proxy | Deployment `quickstart-pd-proxy`，CPU，复用 vLLM 镜像的 Python/aiohttp |
| 网络 | prefill/decode **hostNetwork + ClusterFirstWithHostNet**；proxy 普通 Pod |
| RDMA | 每 GPU Pod `rdma/roce_shared_devices: 2`；NIXL side channel 5600 |
| 模型 | `/mnt/cephfs/models/DeepSeek-V4-Flash-0731-W8A8`（286.5 GB） |
| 引擎参数 | `max-model-len 262144`、`gpu-memory-utilization 0.88`、TP8 |
| EPP | `llm-d-router-endpoint-picker:v1.0.0`；InferencePool selector `llm-d.ai/guide=vllm-pd` |

> 只有 Proxy 进入 EPP 候选集；prefill/decode 带 `llm-d.ai/guide=vllm-pd-internal`，
> 不会被选为 endpoint。

## 2. 部署

```bash
cd guides/optimized-baseline/modelserver/gpu/metax/vllm/scenarios/pd-disagg
cp site-config.env.example site-config.env
vi site-config.env
./deploy.sh
```

部署后会看到：

```text
quickstart-pd-prefill-…   0/1 Running   (加载 286GB)
quickstart-pd-decode-…    0/1 Running   (加载 286GB)
quickstart-pd-proxy-…     0/1 Running   (/health 503，等待两侧)
quickstart-pd-epp-…       2/2 Running
```

## 3. 启动过程与关键日志

### 3.1 Prefill 初始化 NIXL

```text
(EngineCore pid=723) INFO ... init engine (profile, create kv cache, warmup model) took 369.29 s
(EngineCore pid=723) INFO ... kv cache group sizes [64, 64, 256, 4, 8]
(EngineCore pid=723) INFO ... kv lcm block sizes 256
(EngineCore pid=723) INFO ... Creating v1 connector with name: NixlPullConnector and engine_id: d3a976c8-2479-499b-8851-c6ce30211008
(EngineCore pid=723) INFO ... Initializing NIXL Scheduler d3a976c8-2479-499b-8851-c6ce30211008
```

### 3.2 Proxy 健康检查（两侧未就绪时 503）

```text
WARNING health of http://quickstart-pd-prefill:8000 failed: Cannot connect to host ...
"GET /health HTTP/1.1" 503
```

两侧 Ready 后：

```text
"GET /health HTTP/1.1" 200
```

### 3.3 一次请求的 PD 握手（Proxy 日志）

```text
2026-11-29 22:33:14,756 INFO prefill ok: engine=d3a976c8-2479-499b-8851-c6ce30211008 \
  host=10.66.3.39:5600 tp=8 blocks=5 tokens=6
2026-11-29 22:33:15,897 INFO ... "POST /v1/completions HTTP/1.1" 200 856 "-" "Wget"
```

- `engine`：prefill 的 NIXL engine ID；
- `host`：prefill 的 NIXL side channel（NodeIP:5600）；
- `blocks=5 tokens=6`：prefill 返回的 KV block 数与 prompt token 数。

### 3.4 Decode 侧 KV 传输指标

```text
(APIServer pid=1) INFO ... "POST /v1/completions HTTP/1.1" 200 OK
(APIServer pid=1) INFO ... KV Transfer metrics: Num successful transfers=8,
  Avg xfer time (ms)=3.554, P90 xfer time (ms)=6.28,
  Avg post time (ms)=0.535, P90 post time (ms)=0.685,
  Avg MB per transfer=9.2, Throughput (MB/s)=2588.323,
  Avg number of descriptors=259.0
(APIServer pid=1) INFO ... GPU KV cache usage: 0.0%, Prefix cache hit rate: 0.0%,
  External prefix cache hit rate: 100.0%
```

`External prefix cache hit rate: 100%` 表示 decode 的 prompt 全部来自外部（prefill）KV，
未重算 prompt。

### 3.5 Prefill 收到的编排请求

```text
(APIServer pid=1) INFO: 10.233.105.250:43778 - "POST /v1/completions HTTP/1.1" 200 OK
```

请求来自 Proxy Pod（10.233.105.250）；Proxy 对 prefill 使用 `max_tokens=1` +
`kv_transfer_params={"do_remote_decode":true}`，prefill 只计算 KV 并返回描述符。

### 3.6 EPP v1.0 请求链路

```json
{"severity_text":"DEBUG","body":"EPP received request","service.name":"llm-d-epp",
 "x-request-id":"74a289a3-…","eppRequestID":"ce0edf71-…"}
{"severity_text":"DEBUG","body":"EPP sent request body response(s) to proxy",
 "x-request-id":"74a289a3-…","modelName":"deepseek-v4-flash","targetModelName":"deepseek-v4-flash"}
{"severity_text":"DEBUG","body":"EPP sent response body back to proxy","x-request-id":"74a289a3-…"}
```

EPP 只面向 Proxy；prefill/decode 的内部编排不在 EPP 日志中出现。

## 4. 验证结果

```json
{"id":"cmpl-bea107b04cec72d1","model":"deepseek-v4-flash",
 "choices":[{"text":" Then, ask the user: \"What is your name?\" …","finish_reason":"length",
             "token_ids":[5715,14,2997,270,3967,28,582,3085,344,782,2329,11859,2052,270,3967,4782],
             "prompt_token_ids":[63006,44388,295,834,10175,16]}],
 "usage":{"prompt_tokens":6,"completion_tokens":16,"total_tokens":22},
 "system_fingerprint":"vllm-0.30.0-tp8-0764f365"}
```

- `max_model_len`：262144（PD profile 配置）
- `system_fingerprint`：`tp8`（每组 prefill/decode 为单节点 TP8）
- KV 传输：8 次成功，平均 9.2 MB/次，2588 MB/s

## 5. 故障与修复

| 现象 | 原因 | 处理 |
|---|---|---|
| prefill/decode 报 `NCCL/NIXL internal error` | overlay 网络无宿主 RoCE 接口 | Pod 增加 `hostNetwork: true` + `dnsPolicy: ClusterFirstWithHostNet` |
| Proxy `/health` 持续 503 | prefill/decode 尚未 Ready | 正常，等待两侧 `/health` 200 |
| 请求失败且 Proxy 报 “prefill response without kv_transfer_params” | prefill 未返回 KV 描述符 | 检查 prefill 的 `--kv-transfer-config` 与 NIXL 连接；不做静默降级 |
| 两侧启动慢 | 各加载 286.5 GB + TileLang JIT | 正常，首次约 19–25 分钟 |

## 6. 运维命令

```bash
kubectl -n llmd-system get pods -o wide
kubectl -n llmd-system logs deploy/quickstart-pd-prefill -f
kubectl -n llmd-system logs deploy/quickstart-pd-decode -f
kubectl -n llmd-system logs deploy/quickstart-pd-proxy -f
kubectl -n llmd-system logs deploy/quickstart-pd-epp -c epp -f

# 卸载
cd scenarios/pd-disagg && ./deploy.sh uninstall
```

## 7. 与 PP2 的对比

| 维度 | PP2 | PD 分离 |
|---|---|---|
| EPP 端点 | LWS leader | PD Proxy |
| 跨节点 | MCCL/NCCL 流水线 | NIXL KV 拉取 |
| 对外端口 | leader 8000 | proxy 8000 |
| EPP 选路对象 | leader Pod | Proxy Pod |
| 内部编排 | vLLM PP（透明） | Proxy 的 prefill→decode 握手 |
| KV 复用指标 | 无外部 KV | `External prefix cache hit rate` |
