# EPP 与 vLLM 交互及 Token 流程详解

> 适用环境：llm-d router v1.0.0（standalone）+ MetaX vLLM 0.30.0（DeepSeek-V4-Flash-0731-W8A8）
> 命名空间：`llmd-system`；模型服务：单机 Deployment，8×MXC550，端口 **25535**
> 本文所有日志片段均来自本集群实测。

---

## 1. 组件与拓扑

| 组件 | 位置 | 作用 |
|---|---|---|
| `Service/quickstart-epp` | llmd-system | 对外入口，ClusterIP:80 → Envoy 8081 |
| Envoy sidecar | 与 EPP 同 Pod（`envoy-proxy` 容器） | HTTP 入口 + `ext_proc` 过滤 + `ORIGINAL_DST` 转发 |
| EPP（llm-d-router-endpoint-picker） | 与 Envoy 同 Pod（`epp` 容器） | 解析请求、调度打分、选 endpoint、注入目标地址、观测响应 |
| `InferencePool/quickstart` | llmd-system | 声明后端选择规则：`llm-d.ai/guide=optimized-baseline`、targetPort 25535、EPP 地址 9002、FailOpen |
| Deployment `quickstart-metax-vllm` | worker01 | vLLM OpenAI Server，`/v1/completions`、`/v1/chat/completions`、`/metrics` |

```
Client
  │ POST /v1/completions  (Service quickstart-epp:80)
  ▼
Envoy sidecar :8081
  │  ext_proc gRPC → 127.0.0.1:9002（header + FULL_DUPLEX_STREAMED body）
  ▼
EPP :9002
  │  解析 model/prompt → 打分 → 选 Pod → 注入 x-gateway-destination-endpoint
  ▼
Envoy ORIGINAL_DST cluster（use_http_header=true）
  │  转发到 PodIP:25535
  ▼
vLLM :25535
  │  tokenize → prefill → decode → OpenAI 响应（流式或非流式）
  ▼
Envoy → EPP 观察响应（usage/时延）→ Client
```

**关键配置（实测）**

```yaml
# InferencePool
spec:
  appProtocol: http
  endpointPickerRef: {name: quickstart-epp, port: 9002, failureMode: FailOpen}
  selector: {matchLabels: {llm-d.ai/guide: optimized-baseline}}
  targetPorts: [{number: 25535}]
```

```yaml
# Envoy ext_proc
processing_mode:
  request_header_mode: SEND
  response_header_mode: SEND
  request_body_mode: FULL_DUPLEX_STREAMED
  response_body_mode: FULL_DUPLEX_STREAMED
  request_trailer_mode: SEND
  response_trailer_mode: SEND
failure_mode_allow: true
message_timeout: 1000s
# ORIGINAL_DST cluster:
original_dst_lb_config:
  use_http_header: true
  http_header_name: x-gateway-destination-endpoint
```

```yaml
# EPP 调度配置（/config/optimized-baseline-plugins.yaml）
plugins: [queue-scorer, kv-cache-utilization-scorer, prefix-cache-scorer, no-hit-lru-scorer]
schedulingProfiles:
  - name: default
    plugins:
      - {pluginRef: queue-scorer,              weight: 2}
      - {pluginRef: kv-cache-utilization-scorer, weight: 2}
      - {pluginRef: prefix-cache-scorer,       weight: 3}
      - {pluginRef: no-hit-lru-scorer,         weight: 2}
# EPP 启动参数：
# --pool-name quickstart --pool-namespace llmd-system
# --config-file /config/optimized-baseline-plugins.yaml
# --grpc-health-port 9003 --v=2 --tracing=false
```

---

## 2. InferencePool 详解（与 LWS / PD 分离的关系）

### 2.1 InferencePool 是什么

`InferencePool` 是 **Gateway API Inference Extension（GAIE）** 的 CRD
（`inference.networking.k8s.io/v1`，本环境 v1.5.0），用于声明：

> **一组提供同一模型服务的 Pod（成员）+ 它们暴露的推理端口 + 绑定哪个 EPP（Endpoint Picker）**

它**不是** Kubernetes Service，不提供 ClusterIP/VIP，也不经过 kube-proxy 转发；
它只是 EPP 选路的**成员声明与端口约定**。真正的按请求选 Pod 由 EPP 完成。

### 2.2 如何定义

字段说明（GAIE v1）：

| 字段 | 含义 | 本环境取值 |
|---|---|---|
| `metadata.name/namespace` | 池名与命名空间 | `quickstart` / `llmd-system` |
| `spec.selector.matchLabels` | 选择模型服务器 Pod，**仅同命名空间** | `llm-d.ai/guide: optimized-baseline` |
| `spec.targetPorts` | 模型 Pod 暴露的端口；EPP 以 `podIP:port` 寻址 | `25535` |
| `spec.appProtocol` | 应用协议：`http`（HTTP/1.1）或 `kubernetes.io/h2c` | `http` |
| `spec.endpointPickerRef.name/namespace/kind/group/port` | 绑定的 EPP 引用（通常是一个 Service 的 gRPC 端口） | `quickstart-epp` / Service / `9002` |
| `spec.endpointPickerRef.failureMode` | EPP 不可用时的行为：`FailOpen`（放行）或 `FailClosed` | `FailOpen` |

本集群实际对象（`kubectl -n llmd-system get inferencepool quickstart -o yaml`）：

```yaml
apiVersion: inference.networking.k8s.io/v1
kind: InferencePool
metadata:
  name: quickstart
  namespace: llmd-system
spec:
  appProtocol: http
  endpointPickerRef:
    failureMode: FailOpen
    group: ""
    kind: Service
    name: quickstart-epp
    port:
      number: 9002
  selector:
    matchLabels:
      llm-d.ai/guide: optimized-baseline
  targetPorts:
  - number: 25535
```

> `selector` 只匹配**同命名空间**的 Pod；跨命名空间不被支持。

### 2.3 谁消费 InferencePool

- **EPP**：启动参数 `--pool-name quickstart --pool-namespace llmd-system` 指定监听哪个池；
  按 selector 监听 Pod 事件，得到候选 endpoint 集合，并持续抓取每个 endpoint 的
  `/metrics`（`metrics-data-source`）更新 queue / KV-cache / prefix-cache 状态；
- **每次请求**：scorer 打分 → picker 选 endpoint → EPP 返回
  `x-gateway-destination-endpoint=<podIP:port>` → Envoy `ORIGINAL_DST` 转发；
- **standalone 模式（本例）**：chart 内置 Envoy sidecar + EPP，InferencePool 只作为 EPP 的输入；
- **Gateway 模式**：`HTTPRoute.backendRefs` 指向 InferencePool，由 Gateway（Envoy Gateway）
  的 inference 扩展与 EPP 协作解析后端（llm-d router chart 的 gateway 变体）。
- 本环境**未安装 GAIE 的 InferencePool controller**：llm-d EPP 直接 watch Pod 计算成员，
  因此 `kubectl get inferencepool` 只显示 AGE、没有 status，属于正常现象。

### 2.4 与 Kubernetes Service 的区别

| | Kubernetes Service | InferencePool |
|---|---|---|
| 本质 | L4 VIP + kube-proxy/iptables 负载均衡 | CRD：成员选择 + EPP 绑定 |
| 流量入口 | 有 ClusterIP/NodePort/LB | 无 VIP；由 EPP/Envoy 按请求选 Pod |
| 选路粒度 | 连接级（五元组） | **请求级**（可按 queue/KV/prefix 打分） |
| 端口 | `port → targetPort` 映射 | `targetPorts` 直接是 Pod 端口 |
| 谁转发 | kube-proxy | Envoy sidecar（ext_proc + ORIGINAL_DST） |

本例客户端访问的是 `quickstart-epp` Service（Envoy），**不是**模型 Pod 的 Service；
InferencePool 是 EPP 的内部选路依据。

### 2.5 与 LWS（LeaderWorkerSet）的关系

- **InferencePool 与工作负载类型解耦**：它只看 Pod 标签，不关心 Pod 由
  Deployment、StatefulSet、LWS 还是 CubeStack InferenceService 创建。
- LWS 用于多节点推理：一个 LWS group = leader + N 个 worker；只有
  **leader（`worker-index=0`）** 监听 API 端口，worker 只做计算/headless。
  因此池的 selector 必须只选中 leader Pod，例如：

  ```yaml
  selector:
    matchLabels:
      llm-d.ai/guide: optimized-baseline
      leaderworkerset.sigs.k8s.io/worker-index: "0"   # 只选 LWS leader
  ```

  否则 EPP 会把 headless worker 也当作 endpoint，导致连接失败。
- InferencePool 不感知 LWS 的 group/rank/leader 地址；它只看到满足 selector 的
  `PodIP:port`。LWS 扩缩/重建会改变 Pod 集合，EPP 通过 watch 自动更新候选。
- 当前优化基线部署使用**单机 Deployment**（无 LWS），selector 只需 guide 标签。

### 2.6 与 PD 分离（prefill/decode）的关系

PD 分离是"**工作负载 + 推理引擎 + EPP 插件**"的协同，不是 InferencePool 的功能：

| 层 | PD 分离中的角色 |
|---|---|
| 工作负载 | Prefill LWS/Deployment + Decode LWS/Deployment，Pod 标签 `llm-d.ai/role=prefill\|decode`、`llm-d.ai/guide=pd-disaggregation` |
| 推理引擎 | prefill/decode 之间做 KV 传输（NIXL / mooncake 等） |
| EPP | `prefill-filter` / `decode-filter` + 调度 profile：请求先到 prefill，再转 decode |
| InferencePool | 只声明"哪些 Pod 属于这个模型服务"以及端口/EPP 绑定 |

两种常见组织方式：

1. **一个池 + role 标签**：selector 只按 `llm-d.ai/guide=pd-disaggregation`，
   EPP 用 `llm-d.ai/role` 过滤 prefill/decode（本仓库 metax PD 指南采用）；
2. **每 role 一个池**：`prefill-pool` / `decode-pool` 各自 selector + 端口，
   网关/EPP 分别引用。

> 所谓 **"PD set"**（一组 prefill + 一组 decode）是**工作负载层面的集合**；
> InferencePool 只是这个集合中 Pod 的成员视图。池不创建 Pod、不做 KV 传输、
> 也不实现 PD 调度——这些分别由 LWS/Deployment、推理引擎、EPP 插件完成。

### 2.7 与 LWS / PD 的对比小结

| 维度 | 本例（optimized-baseline） | PD 分离示例 |
|---|---|---|
| 工作负载 | 1 个 Deployment（1 Pod，8 卡） | Prefill LWS + Decode LWS（各多节点） |
| InferencePool 数量 | 1 | 1（单池+role 过滤）或 2（每 role 一池） |
| selector | `llm-d.ai/guide=optimized-baseline` | `llm-d.ai/guide=pd-disaggregation`（+ role 过滤） |
| targetPorts | 25535 | prefill/decode 各自端口（如 8000/8200） |
| EPP 插件 | queue / kv-cache / prefix / no-hit-lru | prefill-filter / decode-filter + 调度 profile |
| KV 传输 | 不需要 | 需要（NIXL/mooncake 等） |

### 2.8 常见问题

| 现象 | 原因/处理 |
|---|---|
| EPP 无候选、请求 503 | selector 与 Pod 标签不一致；`kubectl get pods --show-labels` 对照 |
| 连接被拒 | `targetPorts` 与 vLLM 实际端口不一致（本例 25535） |
| 选中了 worker 却连不上 | LWS 场景 selector 未限定 `worker-index=0` |
| `kubectl get inferencepool` 无 status | 本环境无 GAIE controller，EPP 直接 watch Pod，属正常 |
| EPP 挂掉时仍可访问 | `failureMode: FailOpen`（Envoy 放行，但无智能路由） |
| Pod 不在同一命名空间 | InferencePool 不支持跨命名空间选择 |

## 3. 请求全流程（EPP ↔ vLLM）

### 3.1 客户端 → Envoy

客户端访问 `quickstart-epp` Service 的 80 端口，由同 Pod 的 Envoy sidecar 接收（监听 8081）。

### 3.2 Envoy → EPP（ext_proc）

Envoy 的 `ext_proc` 过滤器把**请求头 + 流式 Body**发送给 EPP gRPC `localhost:9002`。
EPP 根据请求体识别 OpenAI 格式（`/v1/completions`、`/v1/chat/completions`），提取 `model` 与 prompt。

EPP 日志（v=2）：

```json
{"level":"info","caller":"handlers/server.go:395","msg":"EPP received request","x-request-id":"3f9ec881-8373-407d-9172-a7dd61e2b7b2"}
```

### 3.3 EPP 调度与选路

EPP 对 InferencePool 中的候选 Pod 运行 scorer（queue / KV cache / prefix cache / no-hit-LRU），
`max-score-picker` 选出得分最高的 endpoint。单副本时只有一个候选：

```json
{"level":"info","msg":"Completed running scorer plugins successfully",
 "incomingModelName":"deepseek-v4-flash","targetModelName":"deepseek-v4-flash","x-request-id":"3907952a-…"}
{"level":"info","msg":"Running picker plugin","plugin":"max-score-picker/max-score-picker"}
{"level":"debug","msg":"Candidate pods for picking",
 "endpoints-weighted-score":[{"Endpoint":{"Name":"quickstart-metax-vllm-76dc64c6dc-hmhct-rank-0",
 "Address":"10.233.105.245","Port":"25535","Labels":{"llm-d.ai/guide":"optimized-baseline",…}},"Score":6}]}
{"level":"info","msg":"Request handled","endpoint":"10.233.105.245:25535"}
```

### 3.4 EPP 注入路由 header

EPP 向 Envoy 返回 header mutation，**清除路由缓存**并指定目标：

```json
{"level":"trace","msg":"Sending request header response",
 "obj":"…set_headers:{header:{key:\"x-gateway-destination-endpoint\" raw_value:\"10.233.105.245:25535\"}} …
        clear_route_cache:true …"}
{"level":"info","msg":"EPP sent request body response(s) to proxy",
 "modelName":"deepseek-v4-flash","targetModelName":"deepseek-v4-flash"}
```

### 3.5 Envoy → vLLM

Envoy `ORIGINAL_DST` cluster 读取 `x-gateway-destination-endpoint`，把请求转发到对应 Pod 的 25535 端口。
vLLM 访问日志（uvicorn）记录来自 EPP Pod IP 的请求：

```text
(APIServer pid=1) INFO:  10.233.119.19:51012 - "POST /v1/completions HTTP/1.1" 200 OK
(APIServer pid=1) INFO:  10.233.119.19:58216 - "POST /v1/completions HTTP/1.1" 200 OK
(APIServer pid=1) INFO:  10.233.119.19:48268 - "POST /v1/chat/completions HTTP/1.1" 200 OK
```

### 3.6 响应回传

vLLM 的响应经 Envoy 流式回传，EPP 在 `response_headers` / `response_body` 阶段观察：

```json
{"level":"trace","msg":"header","key":":status","value":"200"}
{"level":"trace","msg":"header","key":"server","value":"uvicorn"}
{"level":"debug","msg":"HandleResponseBody is triggered","len(responseBytes)":571,"endOfStream":true}
{"level":"info","msg":"EPP sent response body back to proxy","x-request-id":"3907952a-…"}
```

> EPP **只记录响应长度**，不记录 prompt/响应正文（隐私设计）。

### 3.7 后台指标回路（非请求路径）

EPP 内置 `metrics-data-source`，持续拉取 vLLM `/metrics`，为 queue/KV-cache scorer 提供实时状态：

```text
# vLLM 访问日志
(APIServer pid=1) INFO: 10.233.119.19:50074 - "GET /metrics HTTP/1.1" 200 OK
```

```json
{"level":"trace","msg":"Refreshed metrics",
 "endpoint":{"name":"quickstart-metax-vllm-…-rank-0"},
 "metrics":["vllm:num_requests_waiting","vllm:num_requests_running",
            "vllm:kv_cache_usage_perc","vllm:lora_requests_info","vllm:cache_config_info"],
 "updated":"{RunningRequestsSize:0 WaitingQueueSize:0 KVCacheUsagePercent:0 … CacheNumBlocks:8723}"}
```

因此 EPP 的调度依据 = **请求体（prefix 块）+ 各副本近期 /metrics 状态**。

---

## 4. Token 请求与返回过程

以 `/v1/completions`（`return_token_ids=true`）为例：

### 4.1 prompt 编码

1. 客户端发送 prompt 文本；
2. vLLM 使用 `--tokenizer-mode deepseek_v4` 对文本分词，得到 `prompt_token_ids`；
3. 该过程可用 `/v1/completions/render`、`/v1/chat/completions/render` 单独查看（chat 会套 chat template）。

实测（`/v1/chat/completions/render`，messages=`你好`）：

```json
{"request_id":"chatcmpl-85a6ab2b1f818a61",
 "token_ids":[0,128803,30594,128804,128822],
 "sampling_params":{"temperature":1.0,"max_tokens":65555,…},
 "model":"deepseek-v4-flash"}
```

### 4.2 prefill（prompt tokens）

vLLM 对 prompt 做 prefill，产出首 token；指标 `vllm:prompt_tokens_total` 累加，`TTFT` 直方图记录首 token 时延。

### 4.3 decode（生成 tokens）

逐 token 生成；指标 `vllm:generation_tokens_total` 累加，`inter_token_latency` 记录 token 间隔。
流式请求时，每个 chunk 通过 SSE 返回：

```text
data: {"id":"cmpl-be96a7aa-…","object":"text_completion","model":"deepseek-v4-flash",
       "choices":[{"index":0,"text":" Output","finish_reason":null,…}]}

data: {"id":"cmpl-be96a7aa-…","choices":[{"index":0,"text":" diameter",…}]}
…
data: [DONE]
```

### 4.4 返回体中的 token 信息

请求带 `"return_token_ids": true` 时，vLLM 在响应中返回 token ID：

```json
{"id":"cmpl-134b37f6-…","model":"deepseek-v4-flash",
 "choices":[{"text":"\n</pre>\n</div>\n</",
             "token_ids":[201,1718,3548,1018,1718,2512,1018,1718],
             "prompt_token_ids":[19923],
             "finish_reason":"length"}],
 "usage":{"prompt_tokens":1,"completion_tokens":8,"total_tokens":9}}
```

### 4.5 聚合指标（vLLM `/metrics`）

本次测试后实测：

```text
vllm:prompt_tokens_total{engine="0",model_name="deepseek-v4-flash"} 34.0
vllm:generation_tokens_total{engine="0",model_name="deepseek-v4-flash"} 119.0
vllm:request_success_total{finished_reason="stop",…} 1.0
vllm:request_success_total{finished_reason="length",…} 2.0
vllm:time_to_first_token_seconds_count{…} 4.0
vllm:time_to_first_token_seconds_sum{…} 1.2006220817565918
vllm:inter_token_latency_seconds_count{…} 115.0
vllm:inter_token_latency_seconds_sum{…} 2.0280675520189106
```

### 4.6 EPP 对 token 的感知

- EPP **不参与 tokenize/生成**，只解析请求（model、prompt）并观测响应（usage、状态码、字节数）；
- `prefix-cache-scorer` 通过 `approx-prefix-cache-producer` 把 prompt 近似切成块哈希，用于多副本时的前缀缓存亲和；
- 单副本时该分数对选路无实际影响；
- 本部署按官方示例使用 `--no-enable-prefix-caching`，引擎侧前缀缓存关闭，
  `prefix-cache-scorer` 的收益会受限（如需前缀复用需评估打开 `--enable-prefix-caching`）。

---

## 5. 关键日志速查

### 5.1 EPP（`-c epp`）

| 日志 msg | 级别 | 含义 |
|---|---|---|
| `EPP received request` | info | 收到请求，带 `x-request-id` |
| `Completed running scorer plugins successfully` | info | 打分完成（v≥5） |
| `Running picker plugin` | info | 进入 max-score-picker（v≥5） |
| `Candidate pods for picking` | debug | 候选 Pod、地址、分数（v≥5） |
| `Request handled` | info | 选中 endpoint，如 `10.233.105.245:25535`（v≥5） |
| `Sending request header response` | trace | 注入 `x-gateway-destination-endpoint`（v≥5） |
| `EPP sent request body response(s) to proxy` | info | Body 处理完成（含 modelName） |
| `HandleResponseBody is triggered` | debug | 收到 vLLM 响应体（含 `len(responseBytes)`） |
| `EPP sent response body back to proxy` | info | 响应回传完成 |
| `Request latency values are invalid for TPOT calculation` | error | **非流式请求的正常告警**（首 token 时间==完成时间） |
| `Refreshed metrics` / `Current Pods and metrics gathered` | trace | 拉取 vLLM `/metrics` 的状态快照（v=5 时刷屏） |

> **EPP v1.0 日志格式**：JSON 结构变为
> `{"severity_text":"DEBUG","body":"EPP received request","service.name":"llm-d-epp",
> "x-request-id":"…","eppRequestID":"…"}`；上表的 msg 内容不变，
> 可用 `x-request-id`（客户端/Envoy）与 `eppRequestID`（EPP 内部）双 ID 关联。

### 5.2 vLLM（`deploy/quickstart-metax-vllm`）

| 日志 | 含义 |
|---|---|
| `"POST /v1/completions HTTP/1.1" 200 OK` | 请求到达并成功（client = EPP Pod IP） |
| `"POST /v1/chat/completions HTTP/1.1" 200 OK` | chat 请求 |
| `"GET /metrics HTTP/1.1" 200 OK` | EPP 指标采集 |
| `Received request …` | 仅在 `--enable-log-requests` 开启后出现 |

### 5.3 Envoy（`-c envoy-proxy`）

只输出响应 flag 为 NR 的访问日志，通常安静；**不记录 body**。

---

## 6. 观测操作手册

### 6.1 实时看交互

```bash
# EPP 请求生命周期（默认 v=2）
kubectl -n llmd-system logs deploy/quickstart-epp -c epp -f \
  | grep -E 'received request|sent request body|sent response body'

# vLLM 访问日志 + 指标采集
kubectl -n llmd-system logs deploy/quickstart-metax-vllm -f \
  | grep -E 'POST /v1|GET /metrics'
```

### 6.2 看选路细节（临时 v=5）

```bash
V=guides/optimized-baseline/modelserver/gpu/metax/vllm
helm upgrade quickstart $V/offline/charts/llm-d-router-standalone-v1.0.0.tgz -n llmd-system \
  -f guides/recipes/router/base.values.yaml \
  -f guides/optimized-baseline/router/optimized-baseline.values.yaml \
  -f $V/router/values-mirror.values.yaml --set router.epp.flags.v=5

kubectl -n llmd-system logs deploy/quickstart-epp -c epp -f \
  | grep -E 'Candidate pods|Request handled|x-gateway-destination-endpoint'

# 恢复 v=2（去掉 --set 重新 upgrade）
```

> v=5 会产生大量 `Refreshed metrics` trace 日志，仅建议排障时短时开启。

### 6.3 关联一次请求

1. EPP 日志中的 `x-request-id`；
2. vLLM 访问日志中客户端 IP = EPP Pod IP（`kubectl get pod -l llm-d-router-gateway=quickstart-epp -o wide`）；
3. 客户端响应中的 `id`（`cmpl-…` / `chatcmpl-…`）。

### 6.4 查看 prompt / token

| 方法 | 命令/请求 | 说明 |
|---|---|---|
| A. `return_token_ids` | 请求体加 `"return_token_ids": true` | 返回 `prompt_token_ids` + `token_ids` |
| B. render 接口 | `POST /v1/completions/render`、`/v1/chat/completions/render` | 返回 chat 模板渲染后的 token_ids |
| C. 客户端 usage | 响应中的 `usage` | prompt/completion/total tokens |
| D. vLLM 指标 | `curl localhost:25535/metrics \| grep '_tokens_total'` | 聚合 token 计数 |
| E. vLLM 请求日志 | 加 `--enable-log-requests`；DEBUG 级别 | INFO: 请求 ID/参数；DEBUG: prompt 文本/token IDs（需重启，加载约 20 分钟） |

### 6.5 EPP 指标端点

EPP `:9090` 暴露 Prometheus 指标与 `/debug/plugins/state`，但本 chart 部署启用了鉴权（无 token 返回 401）。
如需访问，可在 EPP Pod 内或通过 port-forward 携带 ServiceAccount token：

```bash
kubectl -n llmd-system port-forward deploy/quickstart-epp 9090:9090
TOK=$(kubectl -n llmd-system create token quickstart-epp)
curl -H "Authorization: Bearer $TOK" http://127.0.0.1:9090/metrics
```

---

## 7. 调优与注意事项

1. **prefix-cache-scorer 与 `--no-enable-prefix-caching`**：官方示例关闭了引擎前缀缓存，
   EPP 的 prefix 分数主要起"冷请求分散"作用；若业务有长 system prompt/多轮复用，评估开启
   `--enable-prefix-caching`（需复测显存与稳定性）。
2. **单副本**：所有 scorer 的分数恒定（本次 Score=6），选路逻辑退化为固定后端；
   扩容多副本后 queue/KV/prefix 分数才有区分度。
3. **非流式 TPOT 告警**：`Request latency values are invalid for TPOT calculation` 是
   EPP 对非流式响应的已知行为，不影响请求结果；流式请求可正常计算 TPOT。
4. **FailOpen**：InferencePool `failureMode: FailOpen`，EPP 不可用时 Envoy 仍放行请求（无智能路由）。
5. **EPP 不落 prompt/响应正文**；需要审计正文请用 vLLM 请求日志或外部 tracing/代理。
6. **v=5 日志量**：trace 级别会周期性打印 metrics 刷新，生产建议保持 v=2。

---

## 8. 本环境实际参数

| 项 | 值 |
|---|---|
| EPP 镜像 | `registry.cubestack.io:5000/mirrors/ghcr.io/llm-d/llm-d-router-endpoint-picker:v1.0.0` |
| Envoy 镜像 | `registry.cubestack.io:5000/mirrors/docker.io/envoyproxy/envoy:distroless-v1.39.5` |
| vLLM 镜像 | `registry.cubestack.io:5000/suanova/vllm-metax:0.30.0-maca.ai3.9.0.1010-torch2.10-py312-ubuntu24.04-amd64` |
| 模型 | `/mnt/cephfs/models/DeepSeek-V4-Flash-0731-W8A8`（官方 286.5 GB） |
| 推理参数 | `-tp 8 -pp 1 --port 25535 --max-model-len 65560 --no-enable-prefix-caching` 等官方参数 |
| 命名空间 / Release | `llmd-system` / `quickstart` |
| EPP Service | 单机 `quickstart-epp`；跨节点 `quickstart-mn-epp`；PD `quickstart-pd-epp` |
| Router Chart | `llm-d-router-standalone:v1.0.0` |
| 当前实测场景 | 跨节点 PP2（release `quickstart-mn`）；PD（release `quickstart-pd`） |

---

## 9. 跨节点 PP2：EPP 交互与路由选择

> 对应场景 `scenarios/multi-node/`，实测记录见 [PP2-CROSS-NODE.zh.md](PP2-CROSS-NODE.zh.md)。

### 9.1 端点模型：EPP 只看得到 leader

PP2 由 `LeaderWorkerSet(size=2)` 产生两个 Pod：

| Pod | 角色 | 是否对外 |
|---|---|---|
| `…-vllm-0`（leader） | PP rank 0，监听 8000，TP8 | ✅ 唯一 endpoint |
| `…-vllm-0-1`（worker） | PP rank 1，`--headless`，只参与流水线 | ❌ 不是 endpoint |

InferencePool 通过标签只选 leader：

```yaml
selector:
  matchLabels:
    llm-d.ai/guide: vllm-multinode
    leaderworkerset.sigs.k8s.io/worker-index: "0"
targetPorts: [{number: 8000}]
```

因此 **PP2 的内部并行（TP8 节点内 + PP2 跨节点、NCCL/MCCL 通信）对 EPP 完全透明**；
EPP 看到的只是一个 `NodeIP:8000` 的 OpenAI 端点（hostNetwork 下 Pod IP = 节点 IP）。

### 9.2 单请求的路由选择流程

1. Envoy `ext_proc` 把请求头 + body 发给 EPP（gRPC 9002）；
2. EPP 解析 `model` 与 prompt；`approx-prefix-cache-producer` 把 prompt 近似切块；
3. 对候选 endpoint（本例只有 leader 一个）运行 scorer：
   - `queue-scorer`（权重 2）：`vllm:num_requests_running/waiting`
   - `kv-cache-utilization-scorer`（2）：`vllm:kv_cache_usage_perc`
   - `prefix-cache-scorer`（3）：prompt 块与前缀缓存亲和
   - `no-hit-lru-scorer`（2）：冷请求分散
4. `max-score-picker` 取最高分（单副本时恒为该 leader）；
5. EPP 注入 `x-gateway-destination-endpoint=<leader NodeIP>:8000`，Envoy `ORIGINAL_DST` 转发；
6. leader 内部把请求喂给 PP0，PP0 与 PP1 通过 MCCL/RoCE 流水线协作，token 由 leader 返回；
7. EPP 观察响应（usage/字节数）并记录 TTFT/TPOT。

> 若扩到多个 PP2 group（多个 LWS replicas），每个 group 的 leader 各是一个 endpoint，
> 上述 scorer 就会在这些 leader 之间做真正的负载/缓存感知选路；worker 永远不参与。

### 9.3 PP2 实测关键日志

```text
# leader 初始化（world_size=16 = TP8 × PP2）
(Worker pid=1021) INFO ... world_size=16 rank=0 local_rank=0
  distributed_init_method=tcp://quickstart-mn-vllm-0.quickstart-mn-vllm.llmd-system:29501 backend=nccl

# PP 层划分
(Worker_PP1_TP1 pid=738) INFO ... Hidden layers were unevenly partitioned: [22,21].

# 权重加载 / JIT warmup
(Worker_PP0_TP0 pid=1021) Loading safetensors checkpoint shards: 36% Completed | 17/47 [06:24<11:17]
(Worker_PP0_TP0 pid=1021) INFO ... [kernel_warmup.py:172] JIT kernel warmup starting.

# 验证响应
"system_fingerprint":"vllm-0.30.0-tp8-pp2-95a2ea7b"
```

### 9.4 为什么必须 hostNetwork

overlay 网络下 Pod 只有 Multus 地址，没有宿主 RoCE 接口，MCCL 建连失败：

```text
RuntimeError: NCCL error: internal error
MCCL WARN Failed to execute operation Connect from rank 0, retcode 2
MCCL WARN socketProgress: Connection closed by remote peer
```

修复：LWS Pod 模板加 `hostNetwork: true` + `dnsPolicy: ClusterFirstWithHostNet`，
并申请 `rdma/roce_shared_devices: 2`。修复后 EPP 视角不变（仍是 leader:8000），
但 PP2 数据面才真正可用。

---

## 10. PD 分离：EPP 交互与路由选择

> 对应场景 `scenarios/pd-disagg/`（Prefill TP8 + Decode TP8 + CPU PD Proxy，NIXL）；
> 实测记录见 [PD-DISAGG.zh.md](PD-DISAGG.zh.md)。

### 10.1 端点模型：EPP 只选 PD Proxy

PD 场景有三个工作负载：

| 工作负载 | 标签 | 是否 endpoint |
|---|---|---|
| Prefill Deployment（TP8，KV producer） | `llm-d.ai/guide=vllm-pd-internal` | ❌ |
| Decode Deployment（TP8，KV consumer） | `llm-d.ai/guide=vllm-pd-internal` | ❌ |
| PD Proxy（CPU，OpenAI 入口） | `llm-d.ai/guide=vllm-pd` | ✅ |

InferencePool：

```yaml
selector:
  matchLabels:
    llm-d.ai/guide: vllm-pd
targetPorts: [{number: 8000}]
```

EPP 只面对 CPU Proxy；prefill/decode 通过 ClusterIP Service 由 Proxy 调用，
**不进入 EPP 的候选集**。

### 10.2 PD 请求时序（Proxy 握手）

```text
Client ──/v1/completions──► EPP ──► Proxy
Proxy ──① 原请求 + max_tokens=1 + kv_transfer_params={"do_remote_decode":true}──► Prefill
Prefill ──② 计算 prompt KV，返回 remote_block_ids/engine/host/port/tp_size/num_tokens──► Proxy
Proxy ──③ 原始请求 + 上述 kv_transfer_params──► Decode
Decode ──④ 通过 NIXL 从 Prefill 拉取 KV（side channel 5600），不再重算 prompt──►
Decode ──⑤ 生成 token，经 Proxy/EPP 流式返回──► Client
```

- prefill 自身输出不返回客户端；
- 若 prefill 响应缺少 `kv_transfer_params`，Proxy 直接报错（不静默退化为纯 decode）；
- `/metrics` 等非编排路径由 Proxy 透传给 decode，因此 EPP 的 metrics-data-source 正常。

### 10.3 路由选择流程

- **候选集**：满足 `llm-d.ai/guide=vllm-pd` 的 Proxy Pod（通常 1 个）；
- **打分数据**：EPP 抓取 Proxy `:8000/metrics`（透传 decode 指标），
  得到 decode 的 `num_requests_running/waiting`、`kv_cache_usage_perc` 等；
- **前缀分数**：prompt 由 EPP 在 Proxy 层解析并切块（与 PP2 相同）；
- **选路**：`max-score-picker` 选 Proxy；注入 `x-gateway-destination-endpoint=<proxyIP>:8000`；
- Proxy 内部再做 **prefill → decode** 的固定编排（这一步不是 EPP 的选路）。

> 若要扩展到多组 PD（多个 Proxy/多组 prefill+decode），EPP 会在多个 Proxy 之间打分选路；
> prefill/decode 的配对关系由每组 Proxy 的 `PREFILL_URL`/`DECODE_URL` 决定。
>
> 另一种是 llm-d 原生的 PD 路由：用 `prefill-filter`/`decode-filter` + 两个池/角色标签，
> 由 EPP 直接先选 prefill 再选 decode（本仓库 sglang metax 指南即此模式）。
> vLLM 的 PD 需要 `do_remote_decode` 握手，故本场景把握手封装在 CPU Proxy 中，
> 对 EPP 暴露为单个 OpenAI endpoint。

### 10.4 PD 实测关键日志

**Proxy（一次请求的握手）**：

```text
prefill ok: engine=d3a976c8-2479-499b-8851-c6ce30211008 host=10.66.3.39:5600 tp=8 blocks=5 tokens=6
"POST /v1/completions HTTP/1.1" 200 856 "-" "Wget"
```

**Prefill（NIXL producer 初始化）**：

```text
Creating v1 connector with name: NixlPullConnector and engine_id: d3a976c8-2479-499b-8851-c6ce30211008
Initializing NIXL Scheduler d3a976c8-2479-499b-8851-c6ce30211008
```

**Decode（KV 传输指标）**：

```text
KV Transfer metrics: Num successful transfers=8, Avg xfer time (ms)=3.554,
  P90 xfer time (ms)=6.28, Avg MB per transfer=9.2, Throughput (MB/s)=2588.323,
  Avg number of descriptors=259.0
External prefix cache hit rate: 100.0%
```

**响应**：`system_fingerprint: vllm-0.30.0-tp8-0764f365`（每组单节点 TP8，不跨节点；
与 PP2 的 `tp8-pp2` 形成对比）。

详见 [PD-DISAGG.zh.md](PD-DISAGG.zh.md)。

### 10.5 PP2 vs PD 对比

| 维度 | PP2（跨节点） | PD 分离 |
|---|---|---|
| EPP 看到的 endpoint | LWS leader（1 个/group） | PD Proxy（1 个/组） |
| 跨节点通信 | MCCL/NCCL（流水线） | NIXL（KV 传输） |
| EPP 选路对象 | leader Pod | Proxy Pod |
| 内部编排 | vLLM PP（对 EPP 透明） | Proxy 的 prefill→decode 握手 |
| hostNetwork | 必须（RoCE） | 必须（NIXL/RoCE） |
| 扩展方式 | 增加 LWS replicas（多 leader） | 增加 PD 组/Proxy 副本 |
