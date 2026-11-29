# 离线部署包（llm-d quickstart @ MetaX MXC550）

本目录是**离线部署物料**：镜像 tar、离线 helm chart、values、CRD 和脚本。
离线环境不需要 docker.io / ghcr.io / m.daocloud.io / harbor，只需要：

- `kubectl` / `helm` / `python3` / `skopeo`
- 集群内 registry：`registry.cubestack.io:5000`（节点可解析）
- 共享 CephFS 上的模型：`/mnt/cephfs/models/DeepSeek-V4-Flash-0731-W8A8`

## 1. 物料清单

| 文件 | 内容 | 镜像引用 |
|---|---|---|
| `images/vllm-metax_0.27.0.tar` | MetaX vLLM 0.27.0（~24 GB） | `registry.cubestack.io:5000/suanova/vllm-metax:0.30.0-maca.ai3.9.0.1010-torch2.10-py312-ubuntu24.04-amd64` |
| `images/llm-d-router-endpoint-picker_v1.0.0.tar` | llm-d EPP | `registry.cubestack.io:5000/mirrors/ghcr.io/llm-d/llm-d-router-endpoint-picker:v1.0.0` |
| `images/envoy_distroless-v1.39.5.tar` | Envoy（EPP sidecar） | `registry.cubestack.io:5000/mirrors/docker.io/envoyproxy/envoy:distroless-v1.39.5` |
| `images/busybox_1.38.0.tar` | 验证 Pod | `registry.cubestack.io:5000/mirrors/docker.io/library/busybox:1.38.0` |
| `charts/llm-d-router-standalone-v1.0.0.tgz` | llm-d router chart（本地安装） | — |
| `values/base.values.yaml`、`values/optimized-baseline.values.yaml` | 上游 values 副本 | — |
| `../router/values-mirror.values.yaml` | 镜像引用覆盖（指向集群 registry） | — |
| `../crds/v1-manifests.yaml` | GAIE v1.5.0 InferencePool CRD | — |
| `../base/` + `../render.py` | 模型服务 Deployment 模板 | — |

> 模型权重（286.5 GB）不在本包内：请按主 README 放置到共享 CephFS。
> 上游 chart 默认 Envoy 为 `distroless-v1.33.2`；本包使用 registry 已有的
> `v1.39.5`（ext_proc / original_dst 配置向后兼容）。

## 2. 生成离线包（有网侧，可选复现）

```bash
./save-images.sh          # 导出 images/*.tar（vllm 约 24GB，耗时较长）
```

`images.lst` 记录了每个 tar 的目标仓库和来源。

## 3. 离线部署

```bash
# 1) 导入镜像到集群 registry（推送走 NodePort；清单引用 registry.cubestack.io:5000）
PUSH_REGISTRY=10.66.3.39:31148 ./load-images.sh

# 2) 一键部署（CRD → namespace → 本地 chart → 模型服务）
./deploy-offline.sh
# 镜像已在 registry 中时：
SKIP_IMAGES=1 ./deploy-offline.sh
```

`deploy-offline.sh` 首次运行会基于 `site-config.offline.env.example` 生成
`../site-config.env`（模型路径、端口、TP 等），按需修改后重跑即可。

## 4. 验证

```bash
kubectl -n llmd-system get pods -o wide
kubectl -n llmd-system get inferencepool
IP=$(kubectl get svc quickstart-epp -n llmd-system -o jsonpath='{.spec.clusterIP}')
kubectl run curl-debug --rm -it --restart=Never \
  --image=registry.cubestack.io:5000/mirrors/docker.io/library/busybox:1.38.0 \
  --namespace=llmd-system --env="IP=$IP" -- /bin/sh
# 容器内：
wget -qO- --header 'Content-Type: application/json' \
  --post-data '{"model":"deepseek-v4-flash","prompt":"How are you today?","max_tokens":32}' \
  "http://$IP/v1/completions"
```

## 5. 说明

- **registry 地址**：镜像清单里固定写 `registry.cubestack.io:5000/...`（节点内解析）；
  `load-images.sh` 的 `PUSH_REGISTRY` 可用任意节点 IP:31148（同一个 registry 后端）。
- **换 registry 域名**：改 `router/values-mirror.values.yaml` 与
  `offline/site-config.offline.env.example` 中的前缀即可。
- **完全离线**：本包不依赖公网；helm chart 与 CRD 均已内置。
