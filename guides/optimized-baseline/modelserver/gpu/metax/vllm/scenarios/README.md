# 部署场景（vLLM 跨节点 / PD 分离）

本目录在单机基线（`../`）之外新增两个场景，均使用 **llm-d router + MetaX vLLM + 本地权重**，
并支持 `deploy.sh` / `deploy.sh uninstall`。

| 场景 | 目录 | 工作负载 | GPU | 端口 | 说明 |
|---|---|---|---|---|---|
| A. 跨节点分布式 | `multi-node/` | LeaderWorkerSet size=2（TP8+PP2，nnodes=2） | 2 节点 × 8 卡 | 8000 | **已实测**（v1.0.0 + 0.30.0，hostNetwork，PP2）；见 [PP2 记录](../../docs/PP2-CROSS-NODE.zh.md) |
| B. PD 分离 | `pd-disagg/` | Prefill Deployment + Decode Deployment + CPU PD Proxy | 2 节点 × 8 卡 + 1 CPU Pod | 8000 | NIXL KV 传输；EPP 只选 Proxy；hostNetwork；**已实测**（2588 MB/s）；见 [PD 记录](../../docs/PD-DISAGG.zh.md) |

## 共同点

- 命名空间：`llmd-system`
- 模型：`/mnt/cephfs/models/DeepSeek-V4-Flash-0731-W8A8`（共享 CephFS）
- 镜像：默认 `registry.cubestack.io:5000/suanova/vllm-metax:0.30.0-maca.ai3.9.0.1010-torch2.10-py312-ubuntu24.04-amd64`
  （如尚未导入 registry/保存 tar，先执行 `../scripts/import-image.sh`）
- EPP/Envoy 镜像：集群 registry 中的 v1.0.0 / v1.39.5
- 渲染：共用上级 `render.py`：`python3 ../../render.py <场景目录>`
- 各场景使用独立 helm release（`quickstart-mn` / `quickstart-pd`），互不覆盖；
  但 GPU 资源互斥，切换前先卸载旧场景。

## 快速使用

```bash
# 场景 A
cd multi-node
cp site-config.env.example site-config.env && vi site-config.env
./deploy.sh
./deploy.sh uninstall

# 场景 B
cd ../pd-disagg
cp site-config.env.example site-config.env && vi site-config.env
./deploy.sh
./deploy.sh uninstall
```

## 新镜像导入

```bash
# 在跳板机（新镜像已 docker pull 到本机 daemon）
../scripts/import-image.sh \
  cr.metax-tech.com/public-ai-release/maca/vllm-metax:0.30.0-maca.ai3.9.0.1010-torch2.10-py312-ubuntu24.04-amd64
```

脚本会：保存 `offline/images/vllm-metax_<tag>.tar`（离线物料）并推送到
`registry.cubestack.io:5000/suanova/vllm-metax:<tag>`。

## 与单机基线的关系

- 单机基线（`../`）适合 1 节点 8 卡、官方参数（端口 25535）。
- 跨节点场景适合需要更大 KV/上下文或 PP 的形态（端口 8000，LWS leader 选路）。
- PD 场景适合 prefill/decode 分离与 KV 复用（NIXL），EPP 只面向 PD Proxy。
