# Pixel 6 Pro 弱网缓冲与自动码率验收

2026-12-28，Pixel 6 Pro，Android 16 / API 36，CP1A.260405.005，Flutter Release。系统内存 11827592 KiB，包的 primaryCpuAbi 为 arm64-v8a，按[设备分档](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlPlaybackPolicy.kt)属于高性能档。基线为 `0f4039cd`，APK 与[荣耀修复包](2026-12-28-android-honor-abr.md)逐字节一致。上轮报告 SHA-256 为 `0755484faf0998d1ddb04f5347c6be57e808d6b0f17e633eb294721ab0bf29f1`。

## HLS 连续断网 8 秒

使用[首个 GET 起算的网络轨迹](evidence/2026-12-28-android-oppo-hls-outage/profiles.json)和默认托管重试。3.5 秒开始限速为 60000 B/s，14 至 22 秒中断在途请求、拒绝新请求，随后恢复至 500000 B/s。应用静音，USB 回环服务模拟断流，未调整设备网络。断网前储备取应用计时 14 秒内的最后一个采样，应用计时略早于首个 GET。

| 版本 | 断网前缓冲 ms | 再缓冲次数 | 累计等待 ms | 跨档重复的媒体秒 | 恢复高档画面位置 ms |
|---|---:|---:|---:|---|---:|
| 基线 | 1836 | 1 | 6965 | 7、20 | 19958 |
| 修复 | 9536 | 0 | 0 | 无 | 36116 |

基线能重连，但低档储备不足。服务端记录第 7 秒高档和第 20 秒低档完整下载后又按另一档重取。基线包对这台固件尚未启用[音视频协调加载和已缓冲分片交接](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlMedia3Core.kt)。本轮将这台 Pixel 的完整指纹加入已验证集合，保留原 OPPO、荣耀和电视条件。仅对符合托管重试预读条件的低延迟点播启用，保留显式缓冲限制、直播和 DRM 边界，不改变默认重试预算、解码器准入和电视渲染策略。

修复后两个受影响的请求各退避 550、1100、2200、4400 ms 后完成，40 个视频秒和 50 个音频分片的正文区间连续无重叠。保留已下载的低档内容也有代价。首次采到恢复高档画面的播放位置推迟 16158 ms，该差值未扣除旧版的等待时间，不能直接视为墙钟时差。

## 自动码率振荡

沿用[冻结判据](evidence/2026-12-28-android-pixel-abr/gate.json)及[公共分析工具](../../../tool/playback_network/android_abr_oscillation.py)，设备和基线以本轮回执为准。每条曲线独立冷启动，1 倍速，零预热。要求请求、选中轨通知和可见采样均恰好高 → 低 → 高，零再缓冲，四次带宽脉冲中至少两次写出视频数据。网络记录中的 mitv-abr 前缀为公共工具指定的场景标识。

| 协议 | 曲线 | 命中脉冲 | 可见采样 | 恢复高档画面位置 ms | 累计等待 ms |
|---|---|---:|---:|---:|---:|
| HLS | 短暂回升 | 3 | 156 | 31946 | 0 |
| DASH | 短暂回升 | 4 | 152 | 29947 | 0 |
| DASH | 短暂降速 | 4 | 151 | 26180 | 0 |
| HLS | 短暂降速 | 3 | 156 | 27948 | 0 |

四场均通过。每场完整覆盖 40 个视频秒和 50 个音频分片，未见重叠区间或跨档重复下载。主机任务并发期间，DASH 短暂降速用例等计时稳定后才开始。等待未计入播放，也未重播已通过场次。

## 混合动态范围清单

[新增判据](evidence/2026-12-28-android-pixel-abr/mixed-gate.json)使用相同的短暂回升曲线。以两档 SDR 为基础，加入同为 320×180、标示为 PQ 的 214 kbps 子清单。它指向低档 SDR 样片副本，用于发现不应发出的请求。要求原两档仍能通过振荡判据，且不能请求 PQ 子清单。测试不涉及物理 HDR 输出或实际色调映射。

新手机通过前五场的同一版 APK 在约 4.95 秒时请求了 PQ 清单。Media3 1.11.0 的常规变体格式未完整保留 VIDEO-RANGE，两个同尺寸低档都进入了候选集合，画面几何无法唯一对应选中轨。现在[清单解析器](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlMediaSourceFactory.kt)在交给预读和 ABR 之前，按[首条非快进预览变体的范围](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlHlsVideoRange.kt)保留兼容档位。未声明范围按 SDR 处理，原始格式编号用于关联地址去重前的声明。清单顺序会影响初始范围选择，应用设置的上限仍在该集合内执行。

| 混合清单 | PQ 子清单请求 | 选中档位不匹配记录 | 视频请求切换次数 | 累计等待 ms |
|---|---:|---:|---:|---:|
| 修复前 | 1 | 61 | 8 | 0 |
| 修复后 | 0 | 0 | 2 | 0 |

修复后命中 3 次视频带宽脉冲，156 条可见采样均能匹配唯一选中轨。36.012 秒首次采到恢复高档的画面，40.100 秒结束。

## 证据与范围

- [固件范围测试](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlAdaptiveLoadControlTest.kt)修复前失败，修复后通过。[清单测试](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlHlsVideoRangeTest.kt)4 项通过。Android 库与 Flutter Release 测试包构建成功。
- [安装回执和源码摘要](evidence/2026-12-28-android-pixel-abr/capture.json)与[逐场事件和请求](evidence/2026-12-28-android-pixel-abr/observations.jsonl.gz)保留两次失败。最终包只验证新增混合场景。不同包的原生共享库和 Dart AOT 相同。临时应用已卸载，本轮 ADB 映射已清理。每场仅一次修复后观测，无法给出长期分布。
- 执行 `python3 -B docs/superpowers/reports/evidence/2026-12-28-android-pixel-abr/verify.py` 可复核[结果](evidence/2026-12-28-android-pixel-abr/results.json)。结果 SHA-256 为 `7b38353a26102ed979f6031c9d963bf52067f4b4161056211b20e6956a243b15`。
- 已有[受限档电视](2026-12-26-android-mitv-abr-oscillation.md)、[标准档荣耀](2026-12-28-android-honor-abr.md)和本轮高性能档的振荡记录。固定与上限、缺档回退、同尺寸不同编码、双网络交接沿用[档位矩阵](2026-12-26-android-mitv-ladder.md)、[身份复核](2026-12-26-android-mitv-dash-identity.md)与[交接记录](2026-12-26-android-mitv-abr-handoff.md)。
- Android CAP-ABR 的高性能档覆盖已补齐。[PD-02](../../adr/0008-compatible-quality-and-subtitle-failure-isolation.md)还约束不同 Dolby 路径。当前 HLS 过滤只比较 VIDEO-RANGE，不能用本次结果证明同为 PQ 时普通 HDR 与不同 Dolby 配置能隔离，也没有验证完整 FEL。下一步用同为 PQ 的不同编码配置核对候选档位和子清单请求，禁止以兼容基础层替代要求的完整路径。Android 仍有 12 项尚未整组通过，不更新冻结源码或其他组的验收声明。
