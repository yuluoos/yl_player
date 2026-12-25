# Android 运行时画质上限导致 HLS 停帧与 DASH 失败

2026-12-25 · CAP-ABR · OPPO CPH2065 · Android 12 / API 31 · arm64 Release。基线 `489c80c6`，修复后产品源码清单 `96a779f8`。

[构建和分阶段结果](evidence/2026-12-25-android-abr-caps/results.json) · [脱敏观测](evidence/2026-12-25-android-abr-caps/observations.jsonl.gz) · [源码复核](evidence/2026-12-25-android-abr-caps/source-review.json) · [复测入口](../../../tool/decoder_probe/android_budget/README.md#continuous-playback-and-release-scenarios)

## 复现

用 40 秒双档自有样片，低档 320×180、高档 640×360。HLS 走自动识别，DASH 显式指定格式，包含 10 个各 4 秒的 Period。两者均使用托管网络和低延迟缓冲，应用音量为零。将宽度和高度上限依次设为 320×180 和 160×90。第二条命令没有匹配的档位，却在旧版返回成功。

- DASH 在播放位置 6,353 ms 进入失败状态，错误为 `policy.unsupported`。命令发起者没有机会在原会话内修正上限。
- HLS 从 6,263 ms 到 22,073 ms 一直没有选中视频轨。78 次采样的音轨均处于选中状态，48×48 PixelCopy 缩略图只有一种特征值。到清除上限后画面才恢复。该轮可以播完，只检查完成事件会漏掉故障。
- 原始 HLS 主清单没有声明帧率，设备对手动固定档位另有帧率检查。仅补上两档已有的 24 fps 声明后，旧版仍有 77 次连续采样没有选中视频轨，画面特征值仍只有一种。

## 修复

[Media3 播放核心](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlMedia3Core.kt)此前只在固定画质时校验冲突。自动模式先写入新的宿主约束，再让选轨器异步处理。全部视频都被排除后，HLS 可以继续播放音频，DASH 则在选轨时因没有可用视频返回策略错误。

现在[选轨策略](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlVideoSelectionPolicy.kt)先检查当前目录中是否有一条可解码视频同时符合请求的宽高、码率、设备上限、已有的资源保护和 DASH 色彩限制。显式限制的字段缺失时，该轨道不能证明满足限制。可以选择当前没有选中的低档。自动模式沿用自动选档的编码准入规则。

若所有候选均不满足，只有命令返回 `policy.unsupported`，保留原有上限、模式和会话恢复信息。清除限制、重复原值、暂时没有轨道和纯音频沿用原路径。检查使用当前内容目录，无法保证未来所有 Period 的档位。未修改初始加载、重试、缓冲或解码器选择策略。

## 真机回归

每轮独立启动回环服务，首个 GET 开始计时。采用 `weak-repeat-disconnect-v1`，第 7 至 24 秒限速 46 kB/s、延迟 120 ms，第 11 秒和 19 秒起各断开 1.2 秒。播放位置与服务端经过时间分别记录。

| 用例 | 结果 | 低上限或固定档冲突后 6 至 12 秒的有效画面特征数 | 全程再缓冲次数 / 总时长 |
| --- | --- | ---: | ---: |
| DASH 调整上限 | 通过 | 27 | 2 / 1289 ms |
| HLS 调整上限 | 通过 | 29 | 2 / 1317 ms |
| DASH 手动固定 | 通过 | 27 | 4 / 5441 ms |
| HLS 手动固定 | 通过 | 30 | 4 / 5510 ms |
| DASH 1.25 倍自动 | 通过 | — | 0 / 0 ms |
| HLS 1.25 倍自动 | 通过 | — | 0 / 0 ms |

- 上限用例在 2 秒限制到 320 档，6 秒提交无匹配的分辨率，12 秒提交无匹配的 100 kbps 及超出原上限的固定高档选择。三条命令均被拒绝，之后可固定 320 档，22 秒恢复自动并清除上限。两协议从无效分辨率命令到清除上限各采到 78 个样本，始终选中 320 档，这一段没有新增再缓冲。
- 固定用例在 2 秒选中 640 档，6 秒拒绝冲突的 320 上限，12 秒切回自动，16 秒应用 320 上限，22 秒清除。弱网和手动切换期间仍有再缓冲。表中时长按整场累计，未将每次停顿归因于单一操作。
- 两种手动用例在各阶段检查会话未变、画面尺寸、选中轨道、自动或固定模式和画面变化。末 8 秒均回到 640 档。两轮 1.25 倍速对照只用自动选档，检查画面尺寸和选中轨道的变化，不采样缩略图。
- 另用最初的观测入口和未补帧率的原始清单重放两轮。HLS 和 DASH 在第二条命令与清除上限之间分别采样 76 和 78 次，选中视频轨均无缺失，画面特征值分别有 63 和 65 种，均正常播完。未声明帧率时 HLS 手动固定 320 档仍被设备策略拒绝，自动选档保持有效。 早期观测入口的 `entryPassed` 只代表流程能否完成，判断停帧还需查看 `afterConflictUntilClear` 的画面变化和视频轨缺失数。正式回归入口同时断言命令结果和持续出帧。

## 测试和验收边界

[播放核心测试](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlMedia3FixedVideoTest.kt)在旧版复现 3 项失败，修复后通过。另有[策略测试](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlVideoSelectionPolicyTest.kt)覆盖未知字段和设备限制。最终重点测试 75 项、全量 Android JVM 919 项通过，包含独立回环 RTMP。解码探针 37 项、打包和消费者工具 45 项、JNI 3 个 ABI 校验通过。系统 Python 3.9 缺少 `asyncio.timeout` 导致 5 项中继测试报错，使用已有 Python 3.12.16 重跑网络工具 300 项全部通过。

4 次临时安装均确认安装前与卸载后应用不存在。每次移除本轮端口映射并停止服务，未更改系统网络、蓝牙或音量。手机两个 SIM 卡槽均为空，本轮使用 USB 回环模拟传输中断。真实网络交接和额外设备档位仍待验证。复核原有 52 份声明和历史制品，未将局部用例计为整组通过。整体 52/102，Android 19/33，仍有 14 组阻塞。
