# 荣耀 STF-AL00 断网恢复与自动码率切换

2026-12-28，荣耀 STF-AL00，Android 9 / API 28，固件 9.1.0.225(C00E125R1P9)，arm64-v8a Flutter Release。代码基线 `c4740924`。沿用[上轮默认托管重试](2026-12-28-android-oppo-hls-default-retry.md)，报告 SHA-256 为 `2cd9f67421d086f678898175cdbf0e2140aa47b1fbd86cd6cb4a2884f2c8be71`。基线 APK 与上轮 OPPO 通过包的 SHA-256 相同。此次只在荣耀测试，未重播这台手机已经通过的[普通限速场景](2026-12-21-android-hls-low-latency.md)。

## 断网时为什么卡顿

[连续断开曲线](evidence/2026-12-28-android-oppo-hls-outage/profiles.json)从首次 GET 计时，3.5 秒降至 60000 B/s，第 14 至 22 秒断开在途连接并拒绝请求，恢复至 500000 B/s。应用静音，USB 回环，未切换系统网络。两次均使用默认托管重试，单请求四次退避共计 8250 ms。基线包能重连，但断开前可用储备仅约 6.7 秒，播放到 19.772 秒时出现再缓冲。

[Media3 核心](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlMedia3Core.kt)原先只在已验证的 OPPO 固件及小米电视上启用低档预读保护、音视频协调加载与切档交接。此次加入当前荣耀的完整固件指纹。仅在低延迟、托管网络、无需 DRM、符合默认缓冲条件的点播路径生效，保留静态窗口检查。没有改变重试次数、解码器准入或电视渲染策略。

| 连续断开 8 秒 | 断开前储备 ms | 再缓冲次数 | 累计等待 ms | 跨档重复的视频秒 | 高档恢复位置 ms |
|---|---:|---:|---:|---|---:|
| 基线 | 6705 | 1 | 1863 | 8、25 | 24969 |
| 修复 | 10016 | 0 | 0 | 无 | 35973 |

储备取应用计时第 14 秒前最后一次采样，应用计时略早于服务端首个 GET。两次都播至片尾。修复后 40 个视频秒和 50 个音频分片的正文区间连续，无重复。代价是高档恢复位置推迟 11004 ms。基线会在同一秒重取另一档，本次保留已入队低档并在后续对齐切点升档。没有把预读增加描述成画质恢复加快。

## 码率振荡

[判据](evidence/2026-12-28-android-honor-abr/gate.json)在播放前从[电视判据](evidence/2026-12-26-android-mitv-abr-oscillation/gate.json)复制，仅更新设备和基线。四场使用同一修复包，每场独立冷启动、1 倍速、低延迟、自动选择。[短暂回升与短暂降速](../../../tool/playback_network/android_abr_oscillation.json)均须命中至少两次视频带宽脉冲。下载、选中轨通知、可见采样均须恰好高 → 低 → 高，不能出现再缓冲。网络记录沿用[共用判定工具](../../../tool/playback_network/android_abr_oscillation.py)要求的 `mitv-abr-` 前缀，设备以安装回执为准。

| 协议 | 曲线 | 命中脉冲 | 可见采样 | 恢复高档的采样位置 ms | 累计等待 ms | 结果 |
|---|---|---:|---:|---:|---:|---|
| HLS | 短暂回升 | 3 | 155 | 32044 | 0 | 通过 |
| DASH | 短暂回升 | 4 | 149 | 29979 | 0 | 通过 |
| DASH | 短暂降速 | 4 | 149 | 26092 | 0 | 通过 |
| HLS | 短暂降速 | 3 | 154 | 28197 | 0 | 通过 |

## 范围与复核

- [设备分档](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlPlaybackPolicy.kt)依据系统版本、进程位数及内存。荣耀为 API 28、64 位进程、MemTotal 3804616 KiB，对应标准档。[小米电视](evidence/2026-11-21-android-mitv-api28/identity.json)为 32 位受限档。[OPPO 记录](evidence/2026-12-28-android-oppo-hls-default-retry/capture.json)确认 API 31 和 arm64，未记录总内存。CAP-ABR 仍需确认高性能档覆盖。可先核对原 OPPO 相同设备的内存证据，无须直接重播。高性能档要求 API 29 及以上、64 位进程、系统报告总内存至少 4 GiB。本轮每条仅一次修复包记录，无法推导长期稳定性或跨设备延迟分布。
- [新增固件测试](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlAdaptiveLoadControlTest.kt)在旧实现失败，修复后通过，覆盖固件差异、显式最小缓冲和其他预读策略。Android 库及 Flutter Release 构建通过。两版 APK 的 DEX 不同，Dart AOT、Flutter 和其他原生库一致。
- [构建、来源和安装回执](evidence/2026-12-28-android-honor-abr/capture.json)与[逐场应用事件和 HTTP 记录](evidence/2026-12-28-android-honor-abr/observations.jsonl.gz)包含基线失败。临时包及本轮 ADB 映射已清理。执行 `python3 -B docs/superpowers/reports/evidence/2026-12-28-android-honor-abr/verify.py` 可重算[结果](evidence/2026-12-28-android-honor-abr/results.json)，结果 SHA-256 为 `2be2e9643bc4c2675a84259e61ae471e4a5ac7593940e2c52010eb1b35e26e2f`。
