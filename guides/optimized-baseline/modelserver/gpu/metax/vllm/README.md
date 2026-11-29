# llm-d Quickstart on MetaX MXC550（官方模型 + 离线镜像版）

参考 <https://llm-d.ai/docs/getting-started/quickstart>（Optimized Baseline /
Standalone Router），以及沐曦官方文档
`DeepSeek-V4-Flash-0731-W8A8` 的部署参数。

与上游 quickstart 的差异：

1. 模型服务按本集群硬件改为 **MetaX vLLM + 本地权重**（官方 286.5 GB W8A8）；
2. 所有访问不到的 docker.io / ghcr.io 镜像改为**集群内 registry**
   `registry.cubestack.io:5000/mirrors/…`（daocloud 代理在本集群多次 TLS
   握手超时，故先用它灌入集群 registry；离线包已附镜像 tar）；
3. 提供**离线部署包**（`offline/`：镜像 tar、本地 chart、CRD、脚本）。

---

## 1. 集群事实

| 项 | 本集群 |
|---|---|
| 节点 | 3 control-plane + 2 worker（`cubestack-k8s-worker01/02`） |
| GPU | 每台 worker 8×**MetaX MXC550**（64 GB，`metax-tech.com/gpu`），无 NVIDIA GPU |
| K8s / 运行时 | v1.35.8 / containerd 2.3.5 |
| 模型 | 官方 `metax-tech/DeepSeek-V4-Flash-0731-W8A8`：286.5 GB，`deepseek_v4` 架构，43 层 / 256 experts |
| 共享模型目录 | **`/mnt/cephfs/models` 是 CephFS**（mon 10.66.3.21–23），所有节点可见，只放一份 |
| 网络 | 节点 → docker.io / ghcr.io / huggingface.co 不通；modelscope.cn、m.daocloud.io、harbor.isuanova.com 可达（但不稳定） |

**拓扑**：官方命令为单机 `-tp 8 -pp 1`。286.5 GB 权重在 8×64 GB 显存上
（8×64×0.85=435 GB）可承载，因此模型服务用普通 **Deployment（单机 8 卡）**，
不再需要 LWS/PP2。

> 注意：`/data/DeepSeek-V4-Flash-0731-W8A8`（726 GB，`deepseek_v41` + engram）
> 不是沐曦官方模型，单机放不下，本方案不使用。

## 2. 最终部署形态

```
Client → Service quickstart-epp:80
        → Envoy sidecar (8081) → EPP ext_proc (gRPC)
        → InferencePool quickstart（selector: llm-d.ai/guide=optimized-baseline）
        → Deployment quickstart-metax-vllm（1 Pod，8×MXC550，端口 25535）
        → vLLM serve /models（DeepSeek-V4-Flash-0731-W8A8）
```

- 路由器：llm-d router standalone chart v1.0.0（本地 chart，见 `offline/charts/`）
- EPP 插件：optimized-baseline（queue / kv-cache / prefix-cache / no-hit-lru）
- 模型服务：`registry.cubestack.io:5000/suanova/vllm-metax:0.30.0-maca.ai3.9.0.1010-…`
  （离线包中为 `registry.cubestack.io:5000/suanova/vllm-metax:…`）
- 端口：vLLM 监听 **25535**（官方示例），InferencePool targetPorts 同步为 25535

## 3. 镜像与离线物料

| 组件 | 镜像引用 | 离线 tar |
|---|---|---|
| EPP | `registry.cubestack.io:5000/mirrors/ghcr.io/llm-d/llm-d-router-endpoint-picker:v1.0.0` | `llm-d-router-endpoint-picker_v1.0.0.tar`（72 MB） |
| Envoy | `registry.cubestack.io:5000/mirrors/docker.io/envoyproxy/envoy:distroless-v1.39.5` | `envoy_distroless-v1.39.5.tar`（117 MB） |
| vLLM-MetaX | `registry.cubestack.io:5000/suanova/vllm-metax:0.30.0-maca.ai3.9.0.1010-…` | `vllm-metax_0.30.0-….tar`（14 GB，OCI archive） |
| 验证 Pod | `registry.cubestack.io:5000/mirrors/docker.io/library/busybox:1.38.0` | `busybox_1.38.0.tar`（4.5 MB） |
| Router chart | `llm-d-router-standalone:v1.0.0`（本地 tgz） | `charts/llm-d-router-standalone-v1.0.0.tgz` |
| GAIE CRD | v1.5.0（本地 yaml） | `crds/v1-manifests.yaml` |

- 上游 chart 默认 Envoy 为 `distroless-v1.33.2`；本集群 registry 现成版本为
  `v1.39.5`（ext_proc / original_dst 配置向后兼容，已实测 router Ready）。
- daocloud 备用路径：`m.daocloud.io/docker.io/...` / `m.daocloud.io/ghcr.io/...`
  （本集群 worker 上多次 TLS 握手超时，仅作参考）。

## 4. 目录

```
vllm/
├── deploy.sh                    # 在线一键部署（CRD → ns → router → modelserver）
├── render.py                    # 渲染 {{占位符}} -> _rendered/
├── site-config.env.example      # 站点配置模板
├── crds/v1-manifests.yaml       # GAIE v1.5.0 CRD（内置）
├── router/values-mirror.values.yaml   # 镜像引用覆盖（集群 registry + 端口 25535）
├── base/                        # 模型服务（Deployment + SA）
├── scripts/
│   ├── download-model.sh        # ModelScope 并行/续传下载 -> /data/vllm
│   └── copy-model.sh            # /data/vllm -> 共享 CephFS /mnt/cephfs/models
└── offline/                     # 离线包（脚本/README/chart/values；images 在离线目录）
    ├── save-images.sh           # 有网侧导出镜像 tar
    ├── load-images.sh           # 离线侧导入镜像到集群 registry
    ├── deploy-offline.sh        # 离线一键部署（本地 chart + 本地 CRD）
    ├── images.lst
    ├── site-config.offline.env.example
    ├── charts/llm-d-router-standalone-v1.0.0.tgz
    └── values/                  # 上游 values 副本
```

## 5. 部署步骤

### 5.1 客户端

跳板机已从容器 `cubestack-install-c` 复制 `kubectl` v1.35.8 到
`/usr/local/bin/kubectl`，复用 `~/.kube/config`；`helm` v3.22 已就绪。

### 5.2 下载并放置模型（后台）

```bash
cd guides/optimized-baseline/modelserver/gpu/metax/vllm

# 下载官方模型到 master01:/data/vllm（8 路并行 + 断点续传 + 多轮校验）
./scripts/download-model.sh
./scripts/download-model.sh --status        # 查看进度

# 完成后复制到共享 CephFS（所有节点可见，只需一次）
# 若 CephFS 上已有旧副本（如 726 GB V4.1），用 FORCE=1 覆盖
FORCE=1 ./scripts/copy-model.sh
```

模型下载约 286.5 GB。ModelScope 单流约 6 MB/s 且连接易断，脚本会多轮
续传到清单字节数完全匹配（`ALL_DONE`）为止，可放心后台运行。

### 5.3 部署 router

```bash
kubectl apply -f crds/v1-manifests.yaml
kubectl wait --for=condition=Established crd/inferencepools.inference.networking.k8s.io --timeout=60s
kubectl create namespace llmd-system --dry-run=client -o yaml | kubectl apply -f -
helm upgrade --install quickstart oci://m.daocloud.io/ghcr.io/llm-d/charts/llm-d-router-standalone \
  --version v1.0.0 -n llmd-system \
  -f <repo>/guides/recipes/router/base.values.yaml \
  -f <repo>/guides/optimized-baseline/router/optimized-baseline.values.yaml \
  -f router/values-mirror.values.yaml
```

离线环境用 `offline/deploy-offline.sh`（本地 chart + 本地 CRD）。

### 5.4 部署模型服务

```bash
cp site-config.env.example site-config.env
vi site-config.env        # 确认 MODEL_HOST_PATH / TP_SIZE / VLLM_PORT
python3 render.py
kubectl apply -k _rendered/base
```

`deploy.sh` 把 5.3 + 5.4 串起来（在线环境）。

## 6. 验证

```bash
kubectl -n llmd-system get pods -o wide
kubectl -n llmd-system get inferencepool quickstart

IP=$(kubectl get svc quickstart-epp -n llmd-system -o jsonpath='{.spec.clusterIP}')
kubectl run curl-debug --rm -it --restart=Never \
  --image=registry.cubestack.io:5000/mirrors/docker.io/library/busybox:1.38.0 \
  --namespace=llmd-system --env="IP=$IP" -- /bin/sh
# 容器内：
wget -qO- --header 'Content-Type: application/json' \
  --post-data '{"model":"deepseek-v4-flash","prompt":"How are you today?","max_tokens":32}' \
  "http://$IP/v1/completions"
```

模型首启加载 286.5 GB 权重，readiness 允许约 1 小时（failureThreshold 360×10s）。

## 7. 清理

```bash
helm uninstall quickstart -n llmd-system
kubectl delete namespace llmd-system
kubectl delete -f crds/v1-manifests.yaml   # 视情况
```

## 8. 离线部署

见 `offline/README.md`。核心两步：

```bash
cd offline
PUSH_REGISTRY=10.66.3.39:31148 ./load-images.sh   # 导入 registry
SKIP_IMAGES=1 ./deploy-offline.sh                 # 一键部署
```

## 9. 排障

| 现象 | 处理 |
|---|---|
| EPP 镜像拉取超时（daocloud/外网） | 已改用集群 registry；离线包 `load-images.sh` 可重复导入 |
| Router Pod 2/2 但 probe NOT_SERVING | 启动期正常；EPP health 在 ext_proc 起来后转 SERVING |
| Deployment Pod Pending | 检查 GPU 是否被占（每 Pod 8 卡）、模型路径是否存在、nodeSelector |
| vLLM 启动报模型架构/权重错误 | 确认是**官方 286.5 GB**模型（`DeepseekV4ForCausalLM`），不是 726 GB V4.1 版 |
| 首启很慢 | 正常：286.5 GB 权重加载 |
| 请求 503 / no endpoints | 模型 Pod 未 Ready；InferencePool 选择 `llm-d.ai/guide=optimized-baseline` |
| 改模型/端口 | 改 `site-config.env` 后重新 `python3 render.py && kubectl apply -k _rendered/base` |

## 10. 参考文档

- [EPP 与 vLLM 交互及 Token 流程详解](docs/EPP-VLLM-INTERACTION.zh.md)
  —— 含请求全链路、调度选路、token 请求/返回过程、关键日志与观测命令。
## 11. 场景扩展（vLLM 跨节点 / PD 分离)

- [场景总览](scenarios/README.md)
  - **A. 跨节点分布式**：`scenarios/multi-node/`（LWS size=2，TP8+PP2，2×8 卡）
    —— **已实测**（llm-d v1.0.0 + vLLM 0.30.0；见
    [docs/PP2-CROSS-NODE.zh.md](docs/PP2-CROSS-NODE.zh.md)）
  - **B. PD 分离**：`scenarios/pd-disagg/`（Prefill+Decode+CPU PD Proxy，NIXL KV）
    —— **已实测**（NIXL KV 传输 2588 MB/s；见
    [docs/PD-DISAGG.zh.md](docs/PD-DISAGG.zh.md)）
- EPP 与 PP2 / PD 的交互与路由选择：见
  [docs/EPP-VLLM-INTERACTION.zh.md](docs/EPP-VLLM-INTERACTION.zh.md) 第 9/10 章
- 两个场景均为独立 release（`quickstart-mn` / `quickstart-pd`），均支持
  `./deploy.sh` / `./deploy.sh uninstall`。
- 新推理镜像导入：`scripts/import-image.sh`（保存离线 tar + 推送集群 registry）。
