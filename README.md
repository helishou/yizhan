# 驿站 · 本地模型路由与托盘套件

> 在单张 GPU 的 Windows 机器上管理多个本地大模型：**单端口路由**、**托盘一键换卡 / 让卡**、**Strata ⇄ ComfyUI 显存交接仲裁**。路由与仲裁仅用 Python 标准库，托盘为 PowerShell + WinForms，无需安装额外服务端。

> ⚠️ **个人本机工具集，非官方项目。** 本仓库是围绕 Strata、Basalt、ComfyUI 等本地推理与出图软件编写的周边脚本，与特定安装路径、端口和后端强耦合；这些上游软件的引擎、模型与商标归其各自所有者。脚本按“现状”提供，不附带任何担保。整套工具按**本机回环**使用设计，后端以**免鉴权**方式运行（不校验 API 密钥），**请勿将端口暴露到局域网或公网**。

## 它解决什么

一张 32 GB 显卡无法同时驻留两个大模型，而 Strata 一个服务端口同一时刻只服务一个模型。驿站在前面加一个常驻路由，对外只给一个地址，内部按当前目标模型拉起 / 切换 / 卸载后端，并在聊天与出图（ComfyUI）之间协调显存交接；托盘把这些操作变成“聊天模式 / 画布模式”两次点击。

## 组件

| 目录 | 职责 |
|---|---|
| `router/` | 单端口多模型路由（对外 `:8080`）：按需载入、串行换模型、流式透传、GPU 租约与状态 API。核心 `model-router.py`（纯标准库单文件），附 `reconcile-router.ps1` 等运维脚本。详见 `router/README.md`。 |
| `tray/` | Windows 托盘（`strata-tray.ps1`，WinForms）+ 守护进程（`strata-supervisor.py`）+ VBS 启动器、状态探针、更新脚本与状态图标。双击切换“聊天模式（载入模型）/ 画布模式（卸载让卡）”。 |
| `arbiter/` | GPU 交接守护（`gpu-arbiter.py`，`:8090`）：按 ComfyUI 队列忙闲自动卸载 / 恢复模型，提供手动 free / restore / pause 接口。详见 `arbiter/README.md`。 |

## 目录结构

```
Strata/
├── router/    model-router.py、reconcile-router.ps1、启动 / 修复脚本、README
├── tray/      strata-tray.ps1、strata-supervisor.py、*.vbs、router-call / status-probe / update-*.ps1、图标
├── arbiter/   gpu-arbiter.py、README
└── .gitignore
```

运行后还会在各目录生成日志（`*.log`）、PID / 心跳、运行时状态 JSON 与 `__pycache__/`，这些均已被 `.gitignore` 忽略，不入库。

## 架构与端口

```
客户端 / Hermes / 托盘 / ComfyUI 协调方
                  │  http://127.0.0.1:8080
                  ▼
          model-router.py（常驻，唯一对外端口）
            ├── Strata 引擎    内部 :8099（按 launch profile 拉起 / 重启）
            ├── Basalt / Qwen4 :8098
            └── Basalt / Muse  :8082

 ComfyUI :8188  ◄──── arbiter（:8090）按队列忙闲 + GPU 租约协调让卡 / 回卡
```

| 端口 | 归属 | 说明 |
|---|---|---|
| `8080` | router | 唯一对外入口：OpenAI / Anthropic 兼容路径 + `/router/*`、`/status` |
| `8099` | Strata | router 拉起 Strata profile 的内部端口 |
| `8098` | Basalt | Qwen4 长驻服务 |
| `8082` | Basalt | Muse Glimmer 服务 |
| `8090` | arbiter | 仲裁守护状态 / 手动接口 |
| `8188` | ComfyUI | 出图 / 视频后端（arbiter 与其 `/free`、队列接口协作） |

## 快速开始

**前提**：Windows 10/11；Python 3.11+（`router`、`arbiter` 仅用标准库）；PowerShell 5.1+；已安装 Strata 或 Basalt 本地推理后端；可选 ComfyUI。

1. **配置后端与 profile**
   - Strata：把启动 profile（`*.json`）放在 `%LOCALAPPDATA%\Strata\launch\`，带 `model_name` 的 profile 会被 router 自动发现，新增模型无需改 router 代码。
   - Basalt：维护对应实例的 `basalt_config.json`（Qwen4 `:8098`、Muse `:8082`）。
   - 具体 profile 参数、显存门槛与 YaRN / 视觉 / 草稿头等调优见 `router/README.md`。

2. **启动路由**（常驻 `:8080`）：

   ```bash
   python router/model-router.py              # 正常运行
   python router/model-router.py --dry-run    # 只观察、不真的启停后端
   ```

3. **启动托盘**（可选）：双击 `tray/strata-tray-launch.vbs` 直接拉起托盘；`tray/strata-tray.vbs` 经 `strata-supervisor.py` 守护（supervisor 已在运行时重复执行不会起多份）。也可用 `HKCU\...\Run` 的 `StrataTray` 开机自启。

4. **启动仲裁**（可选，配合 ComfyUI 自动让卡）：

   ```bash
   python arbiter/gpu-arbiter.py              # 自动模式
   python arbiter/gpu-arbiter.py --dry-run    # 只观察不动作
   ```

5. **验证**：

   ```bash
   curl -s http://127.0.0.1:8080/status
   curl -s http://127.0.0.1:8080/v1/models
   ```

> ⚠️ router 占用 `:8080` 后，不要再用 Strata 官方 `start-strata.cmd` 或官方托盘去抢同一端口；模型的载入 / 切换 / 卸载统一由 router 与本套件托盘管理。

## HTTP 接口

router（`:8080`）：

| 方法 | 路径 | 作用 |
|---|---|---|
| GET | `/status` | 当前模型、在飞请求数、GPU 租约、最近切换与载入结果 |
| GET | `/v1/models` | 列出可发现模型及 `loaded` / `available` 状态 |
| POST | `/v1/chat/completions`、`/v1/messages`、`/v1/completions` | 透传到当前引擎（OpenAI / Anthropic 兼容），流式按 chunk 转发、不缓冲整段 |
| POST | `/router/switch` | 切换 / 载入模型：`{"model":"..."}`；`"force": true` 可在已是当前模型时重启以应用新 profile |
| POST | `/router/load`、`/router/unload` | 显式载入 / 卸载当前模型 |
| POST | `/router/pause`、`/router/resume` | 暂停 / 恢复自动切换与协调动作 |
| POST | `/router/lease`、`/router/release` | GPU 租约：出图前把卡让给 ComfyUI，用完归还 |

arbiter（`:8090`）：`GET /status`、`POST /free`、`POST /restore`、`POST /pause`、`POST /resume`；详见 `arbiter/README.md`。

## 常用环境变量（router）

以下为当前版本的常用项，默认值可能随版本调整，**以 `router/model-router.py` 源码为准**：

| 变量 | 作用 |
|---|---|
| `ROUTER_AUTO_RESTORE` | ComfyUI 放卡后是否自动把模型拉回；默认关闭，置 `1` 开启，也可单次 `POST /router/release` 带 `{"restore": true}` |
| `ROUTER_DEFAULT_MAX_TOKENS` | 请求未带 `max_tokens` 时注入的默认输出上限（当前默认约 16384） |
| `ROUTER_STALL_TIMEOUT` | 等待响应头 / 流式首块的停滞超时秒数，超时回 `504`（当前默认约 180） |
| `ROUTER_LOAD_MIN_FREE_RAM_GB` | 载入前要求的最低空闲物理内存（GB），不足直接回 `503`，不硬抢（当前默认约 30） |
| `ROUTER_BASALT_KEEPALIVE` | Basalt 停站用 pause / wake 保活（默认开）；置 `0` 回退为直接结束进程树 |
| `ROUTER_RESTORE_MODEL` | 默认恢复 / 目标模型 id |
| `ROUTER_RESTORE_DELAY` | 恢复 / 重载前的等待秒数 |
| `COMFY_PORT` | ComfyUI 端口（默认 `8188`） |
| `ROUTER_VERBOSE` | 详细日志开关 |

## 行为约定

- **启动不预载**：router 常驻但不预先把模型载入显存；载入由托盘“聊天模式”或 `/router/switch`、`/router/load` 显式触发；ComfyUI 让卡后默认也**不自动拉回**（见 `ROUTER_AUTO_RESTORE`）。
- **单模型驻留、串行换卡**：一张卡同一时刻只放一个大模型；切换前先等在飞请求结束，再停旧后端 / 让卡，然后拉起目标，避免抢显存。
- **流式透传**：`/v1/*` 请求与 SSE 流按 chunk 原样转发，不攒整段、不改写内容。
- **显存不足不硬抢**：载入前检查空闲显存 / 内存，不达标回 `503`（`GpuBusy` / `busy`）；与 ComfyUI 之间通过 `/free` 与租约（lease / release）协调。
- **本机回环、免鉴权**：面向本机客户端设计，后端不校验 API 密钥；没有多用户与公网鉴权，请勿把 `8080` 等端口映射到公网。

## 配置与本地数据位置

- Strata profile：`%LOCALAPPDATA%\Strata\launch\*.json`（自动发现；`*.bak*`、`*.choices.json` 等跳过）。
- Basalt 实例配置：各自安装目录下的 `basalt_config.json`（Qwen4 `:8098`、Muse `:8082`）。
- 本套件的日志、PID、心跳、`update-*.json`、`selected-model.json`、`status-cache.json` 等均为运行时产物，已在 `.gitignore` 中；备份目录（`_backup-*/`、`update-backup-*/`）与散落的 `*.bak` 也不入库。
- 脚本中含本机绝对路径（如 `<Strata 根目录>`、后端安装与数据目录）。迁移到其他机器或用户名不同的环境时，需要全局替换为你的实际路径，并按自己的 profile / 端口调整。

## 文档

- `router/README.md`：路由与 profile 自动发现、VRAM 门槛、空闲卸载、双向让卡、实测速度与已知坑。
- `arbiter/README.md`：仲裁状态机、手动接口、交接实测边界与注意事项。
- `tray/`：托盘与更新脚本，说明见本文件“组件 / 快速开始”及各脚本注释。

## 许可与免责

- 本仓库为个人运维脚本集合，**不是** Strata、Basalt、ComfyUI 或任何上游项目的官方作品；这些上游软件、模型与商标的版权及许可归各自所有者，使用前请遵守其许可条款。
- 本仓库不包含模型权重、不包含 API 密钥或令牌；运行日志与本地状态已通过 `.gitignore` 排除。
- 脚本按“现状”提供，无明示或默示担保；修改 profile、重启引擎或让卡 / 回卡前请自行备份配置，因使用本工具造成的服务中断、显存或数据问题由使用者自行承担。
