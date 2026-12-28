# OPPO HLS 默认托管重试与 8 秒连续断网

2026-12-28，OPPO CPH2065，Android 12 / API 31，CPH2065_11_F.69，arm64 Flutter Release。基线 `84f0b469`。[上轮报告](2026-12-28-android-oppo-hls-outage.md) SHA-256 为 `c9521b7d01c72bf04aa9d384087de20e97c55c525bd574715fdd655814857ca0`。只复测上轮未通过的 `hls-outage`，未重播显式长重试窗口、连接保持、短时波动、DASH 或电视场景。

## 结果

在 OPPO 上用默认托管重试完整播放，8 秒连续断开期间没有再缓冲。旧包数据来自上轮的 `outfix`，两次均为常速、自动选档、低延迟 HLS。上轮应用显式传入当时的默认数值，本次使用[未改动的测试入口](evidence/2026-12-26-android-mitv-abr-oscillation/oscillation.dart.template)，只设置 15 秒读取超时，省略所有重试参数。显式传入三次重试的应用会继续遵守三次限制。

| 指标 | 上轮 | 本轮 |
|---|---:|---:|
| 中断前最后一次采样储备 | 9761 ms | 9776 ms |
| 单请求退避时间总和 | 3500 ms | 8250 ms |
| 播放结果 | 23059 ms 处报 `network.connection_lost` | 40104 ms 处完成 |
| 恢复高档时的播放位置 | 未恢复 | 35946 ms |

沿用[自有样片](evidence/2026-12-26-android-mitv-abr-oscillation/media.sha256)及[连续断开曲线](evidence/2026-12-28-android-oppo-hls-outage/profiles.json)。USB 回环，应用静音。以服务端首次 GET 为起点，3.5 秒时从 500000 B/s 降至 60000 B/s，第 14 至 22 秒断开在途连接并拒绝请求，该阶段交付 0 字节。恢复至 500000 B/s 后，第 24 秒音视频分片均在第四次重试时收到 206 响应，分别从偏移 8192 字节续传，在恢复后 348 和 415 ms 完成。应用计时早于首次 GET，储备取应用第 14 秒前最后一次采样。

两路共记录 8 次重试事件。40 个视频秒和 50 个音频分片正文区间连续，没有跨档重取或重复字节。157 个可见采样，画面、选中轨通知和下载顺序均为高 → 低 → 高。零再缓冲，累计等待 0 ms。

## 行为变化

[网络策略](../../../packages/yl_player_platform_interface/lib/src/options/policies.dart)保留是否省略重试参数的信息，策略比较和哈希也区分这一点。[Android 评估和加载](../../../packages/yl_player_android/lib/src/android_player.dart)使用同一个[策略转换入口](../../../packages/yl_player_android/lib/src/android_codec.dart)。无 DRM、未明确标为直播的低延迟 HLS 在调用方省略三项重试参数时使用 550、1100、2200、4400 ms 退避。原生重试算法、请求预算计数、续传和凭据策略未变。

[适用范围和代价](../../policies.md)包括初始清单请求及自动识别为 HLS 的来源。播放前还不知道清单是否为直播。持续故障时，四次退避比原来的三次多等 4750 ms，另有一次请求耗时。明确标为直播、使用平台默认网络或指定任一重试参数时，不应用此变更。此次为单机、受控网络试验，无法保证任意网络下均有足够储备，CAP-ABR 仍需其他设备档位验收。

## 复核

- 新增[评估与播放一致性测试](../../../packages/yl_player_android/test/android_player_test.dart)在旧实现得到三次重试而失败。修复后该测试和[显式配置及策略范围测试](../../../packages/yl_player_android/test/android_codec_test.dart)通过，修改的 Dart 文件静态分析无问题。
- [采集摘要](evidence/2026-12-28-android-oppo-hls-default-retry/capture.json)记录构建、来源和安装回执。与上轮修复包相比，DEX 和除 Dart AOT 外的原生库摘要一致。已卸载测试包并确认无 ADB 回环映射。
- 运行 `python3 -B docs/superpowers/reports/evidence/2026-12-28-android-oppo-hls-default-retry/verify.py` 可从[原始记录](evidence/2026-12-28-android-oppo-hls-default-retry/observations.jsonl.gz)复核[结果](evidence/2026-12-28-android-oppo-hls-default-retry/results.json)。结果 SHA-256 为 `26497e27f34e042983a0936f0bbca99f50614e8b7a03edccca29f18af9cf5986`。
