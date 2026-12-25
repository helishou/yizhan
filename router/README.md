# Strata 单端口多模型路由（model-router）

一个问题：一张 32 GB 卡装不下 gyro-M（~31.6 GiB）和 gyro-S（24.0 GiB），
而 Strata 一个端口只能服务一个模型。所以对外只暴露**一个端口**，内部
**同一时刻只跑一个模型**，按请求里的 `model` 字段换。

```
client ──▶ :8080  model-router.py ──▶ :8099  serve.server --config launch/<profile>.json
                    (常驻, 永远在线)              (当前模型；换模型时被整体重启)
```

## 启动 / 停止

```bash
python C:/Users/wxy/Strata/router/model-router.py          # 起在 :8080
python C:/Users/wxy/Strata/router/model-router.py --dry-run # 只观察，不真的启停
```

**注意**：router 占用 `:8080` 后，不要再跑 `D:\Strata\start-strata.cmd`（托盘也是它），
两者会抢同一个端口。要停服务就用托盘停止或杀掉 router。

## 模型 ↔ profile（自动发现）

engine=`strata` 的模型不再手写在 router 里：每次 `/status`、`/v1/models`、`/router/switch|load`
都会扫一遍 `C:\Users\wxy\AppData\Local\Strata\launch\*.json`（跳过 `*.choices.json` / `*.bak*`），
每个带 `model_name` 的 profile 就是一个模型 id；同一 `model_name` 有多个 profile 时取上下文最大的那个。

| 请求里的 model id | profile | 上下文 | 视觉 |
|---|---|---|---|
| `muse-glimmer-q4-sakura` | `launch/ud-q4_k_xl-128k.json` | 262144 | 有 `--mmproj` |
| `qwen3.8-flash-next-gyro-gyro-m` | `launch/gyro-m-256k.json`（比 128k 的大，取它） | 524288 | 有 `--vision` |

- id = profile 的 `model_name`；上下文 = 合并 `user_args` 后的 `--ctx` / `--max-context` / `--capacity`；
  视觉 = `--vision` 或 `--mmproj`；想更好看的 label 就往 `STRATA_LABELS` 加一行（可选，不是必须）。
- profile 文件名（`ud-q4_k_xl-128k`、`gyro-m-256k` …）自动成为别名，旧别名表照旧能用。
- **新装模型 = 把 profile 丢进 `launch/`**，不用改 router 代码、不用改别名表；`/status` 一刷新（~2s）就出现。
- engine=`basalt` 的两台（Qwen4 :8098 / Muse :8082）仍写在 `BASALT_MODELS_DEF` 里，它们不是 Strata profile。

**调优约定**：手调参数只写 `user_args`（每次启动 `serve.server` 都会把它合并到 `args` 之上，setup/app
重写 `args` 也冲不掉）；不直接改 `args`/`args_written`；`*.choices.json` 只是 Strata app 自己的选项
记录，router 不读它。改完 profile 让它在已运行的引擎上生效：托盘「重新载入（应用新配置）」=
`POST /router/switch {"model":"...","force":true}` —— 不带 `force` 的 switch 在模型已是 current 时只回
`already loaded`，不会重启引擎。

## 自己的端点

| 方法 | 路径 | 作用 |
|---|---|---|
| GET | `/status` | 当前模型、inflight、最近切换记录（含耗时） |
| GET | `/v1/models` | 两个模型 id 都列出来（客户端可发现），`loaded`/`available` |
| POST | `/router/switch` | `{"model":"..."}` 只切模型，不发请求；`"force":true` 即使已是当前模型也重启（应用改过的 profile） |
| POST | `/router/unload` | 停掉当前模型，腾显存 |
| POST | `/router/pause` / `/router/resume` | 冻结/恢复自动切换 |

其余路径（`/v1/chat/completions`、`/v1/messages`、`/v1/completions` …）原样透传到内部端口，
**流式按 chunk 透传**，不缓冲整段。

## 行为约定

- **懒加载**：router 启动时不预载任何模型，第一次有请求才拉目标模型。
- **换模型串行**：`inflight > 0` 时先等流式请求收完（最多 120 s），再 `taskkill /F /T` 整个
  server 进程树（连 `strata.exe` 一起），确认 `:8099` 释放后才起下一个，避免抢卡。
- **同一模型连续请求**：直接转发，无额外开销。
- **Basalt 停站用 pause/wake 保活（2026-12-24）**：停一个 Basalt 模型时先 `POST /pause {"unload": true}`
  （它的 “External GPU ownership” 路由）：引擎子进程退出，权重 / KV / 视觉侧车全部离开显存，控制
  server（python，约 0.45 GB RAM）留着；只有 pause 被拒（非 200、`unload=busy` 超过 25 s）才回退
  `taskkill /F /T`。重新载入时先 `POST /wake {}`（单模型 server 的 wake 自己会重新载入权重，约 24 s），
  没起来再走原来的 `POST /load` 轮询。实测切到 Basalt 从 ~41.6 s 降到 ~29 s（省下 server 启动的 23 s，
  wake 重新载入要重新付一遍 9–20 s 的权重/视觉 staging）。需要旧行为：`ROUTER_BASALT_KEEPALIVE=0` 起 router。
- **陈旧状态**：`/v1/models` 说 loaded 但 `:8099` 没监听时，router 会重起该 profile。

## 实测时间与速度（2026-11-12，RTX 5090 32 GB）

| 场景 | 结果 |
|---|---|
| `serve.server --config gyro-m-256k.json` 起到 ready | **36 s** |
| 换到 gyro-S（dflash2 + YaRN 512K + vision） | **53 s** |
| M 解码（57 tok prompt） | 61.6–139.5 tok/s，draft 20/21~27/28 |
| S 解码（91 tok prompt） | **179.8 tok/s（冷）/ 193.6 tok/s（热）**，draft 64~65% |
| S 视觉（215 tok 图片 prompt） | **224.2 tok/s**，draft 121/159 (76%) |
| S 专家缓存命中率 | **99.3–99.9%**（decode 期间） |
| 两个模型同时驻留 | **不可能**（31.6 + 24.0 GiB > 32 GB） |

### gyro-S 的 profile（`launch/gyro-s-512k-dflash2.json`）
- `--draft dflash2 --draft-model D:\Strata-data\dflash2\qwen3.8-flash-next-dflash2.q4_0-selq4.pack --draft-fallback none --draft-cap 6`
  （`--mtp` 仍需保留，因为 dflash2 要用 `DIR/draft_vocab.bin`；`--draft-fallback none` = 不加载 MTP 层，省 ~0.9 GiB 显存给专家缓存）
- `--max-context 524288 --rope-scaling yarn --rope-scale 2 --yarn-orig-ctx 262144`（S 训练长度 262144，2× 外推）
- `--vision` + `vision` 块（共用 `mmproj-Qwen3.8-Flash-Next-BF16.gguf`）——视觉实测通过，能逐字读出截图文字
- `--vram-reserve-mib 1792`：引擎在 523 MiB 空闲时明确警告「低于 1024 会驱动分页、解码掉到几 tok/s」，按它的建议抬高
- 不要加 `--resident-cpu-experts`：decode 命中率已经 99.9%，没有可救的未命中

## VRAM 门槛 + 空闲卸载（2026-11-13 实装并实测）

**为什么要有**：router 是懒加载的 —— 只要有一条 chat 请求打到 :8080，它就把 gyro-S 整个拉起（RAM 私有 62 GiB、显存吃满到只剩 200–500 MiB）。ComfyUI 正在跑画布视频时也会被这样顶掉，或者两个引擎同时驻留把 93.7 GiB 内存挤干。

**两个 server 级键（写 profile 顶层，不是 `args`）**

| profile | min_free_vram_mib | idle_unload_s | vram_reserve_mib |
|---|---|---|---|
| `gyro-s-512k-dflash2.json`（默认 restore 模型） | 26000 | 300 | 1792 |
| `gyro-m-256k.json` | 28000 | 300 | 2048 |
| `gyro-s-64k.json` | 26000 | 300 | 1024 |

- `idle_unload_s`：空闲 300s 自动卸载，实测释放 ~28.9 GiB 显存 + ~45 GiB 内存（`POST :8099/unload` 同一效果）。引擎进程保留，下一次请求就地重载，**不重启进程**（实测 37s，冷启动 59–78s）。
- `min_free_vram_mib`：请求/`POST /load` 路径上检查；不达标直接 503 `GpuBusy`，不载入、不碰显存。

**关键坑：服务器的 eager 启动装载绕过 `min_free_vram_mib`。** 用打过补丁的 profile 在只剩 487 MiB 显存的卡上起一个实例，它照样开载（日志 `loading the model (the first start takes a minute or two)`）—— 因为检查只在 `ensure_loaded()`（请求 / `/load`）里，启动路径不走它。所以 router 自己必须在前置关卡住（见下）。

**router 侧改动**（`model-router.py`）
- `stop_server()` + `free_comfy()` 之后、`start_server()` 之前读 profile 的 `min_free_vram_mib`，用 `nvidia-smi --query-gpu=memory.free` 实测，最多等 25s（ComfyUI 的 `/free` 是异步的，实测 15–20s 才真正吐出来）。仍不达标就记 `refused: ... MiB of VRAM free, <profile> needs <n>` 并返回 503，**一个进程都不起**。实测：ComfyUI 持卡、5420 MiB 空闲时请求 gyro-S → 503、`strata.exe` 数量 0、显存不变。
- `serving_model()`（新）区别于 `served_model()`：前者把「已配置但空闲卸载」的模型也算在位，于是空闲卸载后不会整棵重启 server 进程，只让后端就地重载；`/status` 的 `current` 也用它在启动时认领已在位的后端。

**自动恢复默认关闭**（`AUTO_RESTORE=False`）：ComfyUI 放卡之后 router **不再自动把模型拉回来**，`/router/release` 不给 `restore` 时只解租、不重载；租约自然过期也不重载。模型只由「显式请求」或 `POST /router/switch` 载入。要恢复旧行为：`ROUTER_AUTO_RESTORE=1` 起 router，或单次 `POST /router/release {"restore": true}`。`/status` 里的 `auto_restore` 就是当前值。实测：release 后 25 s 无任何 strata 进程；`restore:true` 时 10 s 后 `auto-restore …` 并按门槛载入。

**本机基线（决定阈值，别拍脑袋）**：空卡（只有桌面/浏览器）约 **28.6 GiB 空闲**；ComfyUI 载入视频模型后只剩 **5 GiB 左右**；Strata 自身固定占用约 13 GiB + 专家缓存吃满剩余。所以 26000 的含义是「ComfyUI 必须真的把权重还回来」；要更严格就会误伤（桌面一波动就 503）。

## 双向交接
- 每次要载入 Strata 前，router 会先 `POST http://127.0.0.1:8188/free` `{"unload_models":true,"free_memory":true}`（ComfyUI 没开就跳过并记日志）：否则 ComfyUI 的模型还占着显存，Strata 的 `min_free_vram_mib` 会拒绝加载或驱动开始分页。
- **`/free` 不粘**：ComfyUI 会在下一次生成或自身重启时把权重重新载回来（实测 `/free` 后又涨回 30 GiB 私有内存），所以任何「现在显存够」的判断都要以 `nvidia-smi` 即时读数为准，不能凭 `/free -> 200`。
- 反向（ComfyUI 侧）要由跑生成的那一方负责：跑完自己 `POST /free`，再恢复到 Strata，否则 ComfyUI 留在 RAM 里的权重会让 Strata 加载时内存不够。
- 只 unload 不杀进程 ≠ 释放内存：`/router/unload` 把权重撤出显存，但引擎进程还占着 ~60 GB RAM 做热重载缓存。要让位给 ComfyUI 的大模型（如 Drama3 的 38 GB experts-in-RAM），必须连带把 `strata.exe` 进程杀掉。

## 已知坑

- `strata launch --preset <name>` 用不了：预设库是空的，`launch/*.json` 是 profile 不是 preset。
  要重启某个 profile 就直接 `serve.server --config`。
- git-bash 里 `taskkill //F //T //PID` 会被 MSYS 改写成非法参数，脚本里必须用
  `subprocess.run(["taskkill","/F","/T","/PID",...])`（list 形式，不过 shell）或 PowerShell。
- 用 `( cmd & echo $! )` 记下来的 pid 是子 shell 的，杀了它不会杀掉真正的监听进程 —— 要按
  `netstat` 的监听 PID 杀。


## 已知坑（2026-12-25）：Control 0.1.94 走代理时连接复用串主机，`strata update` 报 404
- 现象：托盘点更新，Control 0.1.93 -> 0.1.94 装好并交接后，第二次读签名 feed 报
  `the update feed could not be read: the update server answered 404 for https://github.com/Niko1221/Strata/releases/latest/download/strata-feed.json`，exit=6。
- 根因在 0.1.94 新加的 `strata_control/netpolicy.py` 连接复用（`_ReuseMixin.do_open`）：连接池只按 `req.host` 当 key。走代理时 `req.host` 对所有目标都是代理地址（本机 127.0.0.1:7897），
  于是为 github.com 建的 CONNECT 隧道被拿去发 release-assets.githubusercontent.com 的资源请求（反过来也有），资源请求落到 github.com 上回 301/404。直连不走代理时没有这个现象。
- 本机热修：`components/control/0.1.94/strata_control/netpolicy.py` 的 pool key 改成 `tunnel_host@host`（有 `_tunnel_host` 时），备份 `netpolicy.py.bak-20261225-reuse-pool`；改完 `strata update --check` 与 `strata update --yes --stop-model --start-again` 都正常（引擎 0.1.93 -> 0.1.94，三套引擎包都升了）。
- 注意：新 Control 版本覆盖安装会把这个热修冲掉——升级后update再报 404 就先看这一条；临时绕法：`NO_PROXY=*`（本机 TUN 模式直连 github 也通）。
- 引擎更新后 router 没重启，`engine/current`、`control/current` 两个 junction 还是 0.1.93，已手工重指到 0.1.94（router 下次启动的 sync_engine_link / sync_control_link 本来自动做）。
