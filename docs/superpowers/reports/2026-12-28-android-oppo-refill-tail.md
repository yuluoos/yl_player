# OPPO CPH2065 极弱网恢复与软解末帧定位

2026-12-28，Android 12 / API 31，arm64-v8a，固件 Q.202206292303。基线 `8c16d53f`。本轮只测手机，使用静音本地样片和独立测试包。未更改系统网络或音量。

## 极弱网恢复

针对[上次未过的六场](2026-12-25-android-abr-delivery.md)，使用相同的 [40 秒媒体清单](evidence/2026-12-26-android-mitv-abr-oscillation/media.sha256)、[网络配置](../../../tool/playback_network/android_refill_diagnostics.json)和 [Release 探针](../../../tool/decoder_probe/android_budget/release_scenarios.dart.template)。每场独立启动本机回环服务，经 ADB 反向转发，首个 GET 开始计时，使用强 ETag。7 至 24 秒带宽降至 34000 B/s，11 和 19 秒各断开 1.2 秒。恢复波动与跨段波动分别从 32 和 29 秒再次限速，38 秒恢复。媒体约 2 秒限档、16 秒固定低档、22 秒恢复自动并解除上限。

原包六场均播放至片尾，全部因中途缓冲失败。以最早降速的 DASH 为例，限档后媒体位置 2324 ms 已无储备，高低两档出现重叠下载。调整后在 2364 ms 仍有 1636 ms 储备，该场没有跨档重叠。[Media3 核心](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlMedia3Core.kt)对匹配此固件的托管低延迟点播启用现有音视频同步预读、重试储备及限档交接。保留静态窗口判断，显式直播、受保护内容及用户指定缓冲上下限不启用新增路径。没有在手机上启用电视渲染器特例。

[复核工具](../../../tool/decoder_probe/android_budget/verify_refill.py)按第 1 阶段首次到达 4 秒和第 4 阶段首次到达 22 秒的计数差计算中途缓冲。全程累计等待取结束时的再缓冲计时，不含起播耗时。恢复后要求自动播放时可见档位没有再次降低，且媒体 32 秒以后至少有三幅不同的高档画面。重复字节按同一媒体资源交叠区间计算，不包括初始化片，也不合并不同档位。

| 轨迹 | 协议 | 中途次数 原 → 新 | 全程等待 ms 原 → 新 | 重复字节 原 → 新 |
|---|---|---:|---:|---:|
| 提前降速 | DASH | 2 → 0 | 8018 → 1585 | 68345 → 213506 |
| 提前降速 | HLS | 2 → 0 | 6376 → 0 | 110889 → 0 |
| 恢复波动 | DASH | 1 → 0 | 3626 → 0 | 76568 → 162235 |
| 恢复波动 | HLS | 2 → 0 | 6123 → 0 | 110889 → 0 |
| 跨段波动 | DASH | 1 → 0 | 3527 → 1556 | 76568 → 194749 |
| 跨段波动 | HLS | 1 → 0 | 3756 → 0 | 110889 → 0 |

首版修复包 `paired` 六场中途缓冲均为零，五场通过完整复核。跨段波动 HLS 虽通过探针，仍在 38951 ms 从 640 宽回落到 320 宽。服务器记录显示最后一段第 4 片高档完整写出后，又写出了同一片的低档版本。[HLS 交接](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlHlsVideoHandoff.kt)在音视频分离、非独立分片的静态播放列表上，若已收到结束标记且没有尾部零散分片，核对最后一片的结束时间、加载状态、已选档位及排除状态，在没有后续媒体时跳过重复自适应决策。此修复也适用于之前已启用交接的小米电视，本轮未在电视上复测。

`finalhls` 只复测上述未过的一场，35940 ms 采到高档，片尾有 20 幅不同高档画面，最后一片只下载高档。最后一段首片仍有从低到高的重叠。表中“新”使用每场最新记录。六场均有通过证据，跨两个构建，未重复运行已通过的五场。三个 Release 包的 Dart、Flutter 和 FFmpeg 动态库摘要一致。

- 中途累计缓冲 9 次、22872 ms 降至零。全程累计等待由 31426 降至 3141 ms。剩余两次都在 DASH 解除限档之后，分别在媒体 22101 和 22295 ms 采到缓冲耗尽。
- 服务器总写出由 14604764 降至 10459117 字节。同资源重复字节从 554148 增至 570490。HLS 降至零，DASH 由 221481 增至 570490。提前降速场次中第 2 段四个低档视频分片均再次下载，第 6 段在解除限档附近也有重读。下一步优先查 DASH 交接时保留已加载视频的条件。
- 每组只有单次通过记录。本机回环受控轨迹不能代表公网分布，也没有覆盖其他手机固件的自动选档振荡。CAP-ABR 保持未关闭。

## 软解跳到最后一帧内部

[新增真机用例](../../../packages/yl_player_android/android/src/androidTest/kotlin/dev/ylplayer/yl_player_android/YlFormatDecodeInstrumentedTest.kt)在独立原生 Debug 测试包中受控选择软解，使用真实 FFmpeg 和 PixelCopy。样片为 MPEG-PS AVC/MP3，320×180、24 fps。首个 250 ms 暂停点显示红色。3999 ms 落在末帧 PTS 3981356 µs 与节目末尾之间。原包暂停定位没有新画面，播放中定位直接结束，均无提交时间戳。

[软解引擎](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlNativeFallbackEngine.kt)按显示顺序记录最大 PTS 及对应时长，不持有压缩包。仅在可定位的非直播源上，解码器排空后既无已提交画面也无延迟画面、且末帧能覆盖目标时，允许按该 PTS 再定位一次。重读时跳过音频，不回退公开进度。可能多读末个 GOP，未验证远端流量与功耗。

修复前 0/2，修复后 2/2。暂停位置保持 3999 ms，像素 RGB 为 236、235、236。两个用例都只提交一次 3981356 µs，随后正常结束。独立包使用受控解码路径，未验证硬解、HDR 或外接显示。CAP-DECODE、CAP-FORMAT、REG-VIEW 仍有其他验收要求。

## 复核与归档

运行 `python3 -B docs/superpowers/reports/evidence/2026-12-28-android-oppo-refill-tail/verify.py` 校验[采集清单和原生记录](evidence/2026-12-28-android-oppo-refill-tail/capture.json)、[逐场采样和请求](evidence/2026-12-28-android-oppo-refill-tail/observations.jsonl.gz)及[重算结果](evidence/2026-12-28-android-oppo-refill-tail/results.json)。结果 SHA-256 为 `0f36431eb5546446ce781e83ca2407b1d7c4af0dac0d8615f14458dd0e12a814`。测试包已卸载，ADB 反向转发已清空。Release AAR 构建通过，四个新增 JVM 测试分别验证机型范围、软解末帧和 HLS 末片边界。

平台支持文档更新至 dev.9 后，既有 Android DASH、Period 和 RTMP 验收引用的 dev.8 文件内容发生变化。将三处路径指向从 `4d1ae2f4` 保存的[原版快照](evidence/2026-12-26-android-mitv-public-rtmps/platform-support-dev8.md)，与既有 SHA-256 一致。原验收结论和样本摘要不变。

本次台账承接以下记录，保留原报告及摘要。

- [DASH 档位身份](2026-12-26-android-mitv-dash-identity.md) `de32e8db9a76f6bbea9475b254a667d75a023920bac3581c98b586088e2fa5ca`
- [软解预览](2026-12-26-android-mitv-software-preview.md) `56c79a67b58593c798fcedd2bc32a821376c54a05f6e8cf5062796c35a678c4b`
