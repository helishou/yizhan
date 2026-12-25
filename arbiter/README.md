# GPU 交接控制策略（Strata ⇄ ComfyUI，单张 32 GB 卡）

## 状态机

```
LLM_RESIDENT (默认)          GPU_FOR_COMFY
 Strata loaded ~31GB  ──1──>  Strata unloaded, ComfyUI 跑任务
      <──────2────────────────
```

1. **进**：派发 ComfyUI/画布任务前 `POST 127.0.0.1:8080/unload?wait=300`（等当前轮序列结束再释放，当前对话轮不断）。
2. **出**：ComfyUI 队列连续空闲 ≥ IDLE_S（默认 30s）→ 先 `POST :8188/free` 卸 ComfyUI 驻留模型，再 `POST :8080/load` 恢复 Strata。

## 守护规则（arbiter, :8090）

| 条件 | 动作 |
|---|---|
| ComfyUI queue_running/pending 非空 且 Strata loaded | `POST :8080/unload?wait=300` |
| ComfyUI 队列空闲 ≥ IDLE_S 且 Strata unloaded | `POST :8188/free` → `POST :8080/load` |
| ComfyUI 进程消失（崩溃/被杀） | 视同空闲 → 走恢复路径（失败恢复） |
| Strata 引擎死 | 不动作（由托盘/start-strata.cmd 负责拉起） |

反向保护由 Strata 自带：任何生成请求触发 `ensure_loaded`，GPU 被占时抛 **GpuBusy**，不会抢占 ComfyUI。

## Agent 侧约定

- 短任务窗口（<当前轮能撑完）：`/unload?wait` → 后台跑 ComfyUI（脚本无需 LLM）→ 完成通知 → `/load`。
- 长窗口需要继续对话：把会话挂 **cc-proxy (:3050)**（云端模型，不占本地 GPU）或 LAN 3070（`192.168.1.68:8080`，需在线）。
- ComfyUI prompt_generator 若配了本地 :8080，窗口内会吃到 GpuBusy —— 窗口期避免该节点或挂远端。

## 手动接口（arbiter）

- `GET  :8090/status` — 状态机快照 + 两侧 loaded/queue
- `POST :8090/free` / `POST :8090/restore` — 手动进/出 GPU_FOR_COMFY
- `POST :8090/pause` / `/resume` — 暂停自动决策（调试、特殊任务）

## 运行

```bash
python C:/Users/wxy/Strata/arbiter/gpu-arbiter.py            # 自动模式
python C:/Users/wxy/Strata/arbiter/gpu-arbiter.py --dry-run  # 只观察不动作
```

建议加 HKCU Run 自启（与 StrataTray 并存）。日志：`C:\Users\wxy\Strata\arbiter\arbiter.log`

## 实测边界（2026-11-12，gyro-m 256k）

| 项目 | 实测值 |
|---|---|
| `POST /unload?wait=20`（引擎空闲时） | **5s** 返回 `{"status":"unloaded"}`（是 JSON，不是纯文本） |
| 释放 VRAM | 31.65 GiB → 2.98 GiB，**约 28.1 GiB 全部归还**（剩余为 ComfyUI 驻留+桌面） |
| 释放系统内存 | 空闲 14.7 → 59.0 GiB，**约 44 GiB**（权重/专家缓存/KV 一起走） |
| 重载（任何生成请求 auto-load） | **约 3s**（`prompt_ms≈2.8s`，权重从 RAM 缓存回灌，NVMe 不重写） |
| `/v1/models` status | loaded ⇄ unloaded 实时可查 |

## 边界警示（实测源码+配置确认）

1. **`min_free_vram_mib` 默认 0（未启用）**：当前 launch 只传 `--vram-reserve-mib`。窗口期内任何杂散 :8080 请求会 auto-load **且不检查空闲 VRAM** → 与 ComfyUI 撞车 OOM。修法：`run-*.bat` / launch args 加 `--min-free-vram-mib 24000`（加载前等/验空闲 VRAM，最多等 15s，不够抛 GpuBusy）。
2. **`--idle-unload` 未开**（默认 0）：想要「闲置 N 秒自动释放」可在启动参数加 `--idle-unload 600`，与 arbiter 不冲突。
3. 重载 3s 依赖权重仍在 RAM 页缓存里；若整机 RAM 也紧张（可用 <30 GiB），重载会走冷读、显著变慢。
