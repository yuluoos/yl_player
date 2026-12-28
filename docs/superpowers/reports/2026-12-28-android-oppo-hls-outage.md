# OPPO 自动 HLS 低档预读与持续断网

2026-12-28，OPPO CPH2065，Android 12 / API 31，CPH2065_11_F.69。Android 基线为 `0a5c2600`。[前次画质恢复报告](2026-12-28-android-oppo-hls-recovery.md) SHA-256 为 `e24aef1944834a0f42da638e8e4b854ff1c81db41ef0e0fcd7c26d09bd3a48a6`。本轮只新增持续断网轨迹，对照组失败后才运行对应的修复包。没有重播已通过的短暂回升、短暂降速、DASH 或电视场景。

## 真机结果

两种可恢复的断网条件下，旧包各卡顿一次，修复包均完整播放且零再缓冲。默认重试下连续断开 8 秒仍然失败，CAP-ABR 保持未完成。

| 8 秒中断条件 | 旧包储备 ms | 修复包储备 ms | 旧包表现 | 修复包表现 |
|---|---:|---:|---|---|
| 连接保持、零交付，默认重试 | 5759 | 9767 | 再缓冲 2669 ms | 播放完成，零再缓冲 |
| 连接连续断开，显式长重试窗口 | 5976 | 10072 | 再缓冲 2953 ms | 播放完成，零再缓冲 |
| 连接连续断开，默认重试 | 7020 | 9761 | 19930 ms 处失败 | 23059 ms 处失败 |

通过的两场均有 157 个可见采样，画面、轨道通知和下载记录均为高 → 低 → 高。恢复高档画面分别在 35938 和 35943 ms。每场均覆盖 40 个视频秒和 50 个音频分片，正文无跨档重复，字节区间连续。长重试窗口组的第 24 个视频分片断开前已交付 6144 字节，重连后续传余下 27590 字节。默认重试组在网络恢复前耗尽重试，缓冲消耗后报 `network.connection_lost`，有分片未传完。

使用独立 Flutter Release 应用静音播放 [40 秒自有样片](evidence/2026-12-26-android-mitv-abr-oscillation/media.sha256)，USB 回环，常速、自动选档、低延迟缓冲。两条[网络曲线](evidence/2026-12-28-android-oppo-hls-outage/profiles.json)均从服务端第一次 GET 起算。带宽从 500000 B/s 在 3.5 秒降至 60000 B/s，在第 14 至 22 秒停止交付，再恢复到 500000 B/s。连接保持组保留请求，断开组中止在途请求并拒绝期间的新请求。手机网络设置未变。缓冲值取应用计时第 14 秒之前最后一次采样，应用计时略早于首次请求。恢复画面按媒体播放位置记录。

## 修复与边界

[选档器](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlFixedVideoTrackSelector.kt)原先在低档队列装满且附近有对齐切点后允许把目标从 10 秒缩至 6 秒。现在如果 Media3 折减后的带宽预算连最低档也覆盖不了，优先保留原有 10 秒目标。带宽直接跳到高档时继续取样，避免先消耗 4 秒队列导致升档确认过期。若预算能支撑低档但尚不能升档，仍可缩短预读。升档和重置会清除保护状态。未提高字节上限，未改变固定档、直播和 DASH 的缓冲策略。保留深队列可能推迟高档出画，本轮未重新测量上轮短时波动的恢复时刻。

[托管网络策略](../../policies.md)约束每个请求的重试次数与退避时间。默认三次共等待 3500 ms，连续断开时可能早于网络恢复耗尽，不允许通过重新打开同一请求重置预算。[测试入口差异](evidence/2026-12-28-android-oppo-hls-outage/probe.patch)只为长窗口组显式使用 `YlNetworkPolicy.managed(maxRetries: 4, baseRetryDelay: Duration(milliseconds: 550))`，四次共等待 8250 ms。该配置会延后永久故障的报告。没有更改库默认值，也未将这组结果记作默认策略通过。

## 复核

- [新增单测](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlVideoSelectionPolicyTest.kt) `hlsOutageKeepsReserveUntilTheLowestTierFits` 在旧代码上失败，修复后单独运行通过。Android Release 库和 arm64 Flutter Release 包构建通过。
- [安装回执与构建摘要](evidence/2026-12-28-android-oppo-hls-outage/capture.json)和[播放器事件与请求](evidence/2026-12-28-android-oppo-hls-outage/observations.jsonl.gz)覆盖全部尝试。旧包和长窗口对照包的 DEX 相同，长窗口对照包和修复包的原生库及 Dart AOT 摘要相同。复测前等待主机计时连续稳定，未暂停其他任务。测试完成后已确认手机上无临时包和回环映射。
- 从仓库根目录执行 `python3 -B docs/superpowers/reports/evidence/2026-12-28-android-oppo-hls-outage/verify.py` 可复核每次运行。[结果](evidence/2026-12-28-android-oppo-hls-outage/results.json) SHA-256 为 `cd858a82c726363ab67c03036fa115e5722158b22433844d189808ba62d112d0`。
