# 场景 B：vLLM PD 分离部署（Prefill + Decode + CPU PD Proxy）

## 拓扑

```
Client → Service <release>-epp:80 → Envoy → EPP
                                      │ 只选 PD Proxy（llm-d.ai/guide=vllm-pd）
                                      ▼
                            Deployment <release>-proxy（CPU，:8000）
                              │ 1) 请求 → prefill（max_tokens=1，
                              │    kv_transfer_params={"do_remote_decode":true}）
                              │ 2) 取回 KV 描述符 → 原始请求 + 描述符 → decode
                              ▼
        ┌───────────────────────────┴───────────────────────────┐
        ▼                                                       ▼
  <release>-prefill（1 Pod，TP8，KV producer）         <release>-decode（1 Pod，TP8，KV consumer）
       Service <release>-prefill:8000                       Service <release>-decode:8000
       每 Pod 8×MXC550 + rdma/roce_shared_devices:2          NIXL KV 传输（side channel 5600）
```

- **PD Proxy**（CPU，复用 vLLM 镜像的 Python/aiohttp）实现 vLLM disaggregated-serving 握手：
  1. 向 prefill 发请求（`max_tokens=1`、`kv_transfer_params={"do_remote_decode":true}`），
     prefill 返回 KV block 描述符；
  2. 把**原始请求**连同描述符转发给 decode，decode 通过 NIXL 拉取 KV，不再重算 prompt。
- prefill/decode 使用 `--kv-transfer-config`：
  - prefill：`{"kv_connector":"NixlConnector","kv_role":"kv_producer"}`
  - decode：`{"kv_connector":"NixlConnector","kv_role":"kv_consumer"}`
- 两侧必须一致：tokenizer（`deepseek_v4`）、TP=8、`max-model-len`、GPU 显存利用率。
- `VLLM_NIXL_SIDE_CHANNEL_HOST` 取 Pod IP（默认 localhost 对端不可达）。
- EPP 只选 Proxy；prefill/decode 带 `llm-d.ai/guide=vllm-pd-internal`，不会进入池。

## 前置

- 两台 GPU 节点各 8 卡空闲（本场景占 2×8 = 16 卡 + 1 个 CPU Pod）
- RDMA 可用（本集群验证：`rdma/roce_shared_devices: 2`）
- 模型已就位于 `MODEL_HOST_PATH`
- 与单机基线 / 跨节点场景互斥；切换前先卸载旧场景

## 部署 / 卸载

```bash
cd guides/optimized-baseline/modelserver/gpu/metax/vllm/scenarios/pd-disagg
cp site-config.env.example site-config.env
vi site-config.env

./deploy.sh                # 部署
./deploy.sh uninstall      # 卸载（保留 ns/CRD）
DELETE_NAMESPACE=1 DELETE_CRD=1 ./deploy.sh uninstall
```

## 验证

```bash
kubectl -n llmd-system get pods -o wide
# 期望：prefill 1/1、decode 1/1、proxy 1/1、epp 2/2
IP=$(kubectl get svc quickstart-pd-epp -n llmd-system -o jsonpath='{.spec.clusterIP}')
kubectl run curl-debug --rm -it --restart=Never \
  --image=registry.cubestack.io:5000/mirrors/docker.io/library/busybox:1.38.0 \
  --namespace=llmd-system --env="IP=$IP" -- /bin/sh
# 容器内:
wget -qO- --header 'Content-Type: application/json' \
  --post-data '{"model":"deepseek-v4-flash","prompt":"Hello","max_tokens":16}' \
  "http://$IP/v1/completions"
```

Proxy 日志会打印 PD 握手信息（engine/host/port/blocks/tokens）。

## 实测部署记录

本场景已在当前集群实测通过（llm-d **v1.0.0** + vLLM-MetaX **0.30.0**）：

- Prefill（worker01，hostNetwork 10.66.3.39:8000）与 Decode（worker02，
  10.66.3.40:8000）均 `1/1 Ready`；Proxy `1/1`，EPP `2/2`
- Proxy 握手：`prefill ok: engine=… host=10.66.3.39:5600 tp=8 blocks=5 tokens=6`
- Decode KV：8 次传输，平均 9.2 MB/次，**2588 MB/s**，
  `External prefix cache hit rate: 100%`
- 端到端 `system_fingerprint: vllm-0.30.0-tp8`
- 详细日志与排障见 [docs/PD-DISAGG.zh.md](../../docs/PD-DISAGG.zh.md)

## 说明

- Proxy 的 `/metrics` 透传 decode 的 `/metrics`，EPP 的 metrics-data-source 可正常工作。
- 若 prefill 响应缺少 `kv_transfer_params`，Proxy 会返回错误而不是静默退化为纯 decode。
- 新镜像默认 `0.30.0-maca.ai3.9.0.1010`；如尚未导入 registry，先执行
  `../../scripts/import-image.sh`。
- PD 对 KV 传输稳定性敏感；若 NIXL/RDMA 异常，先检查 RDMA 设备与 side channel 端口。
