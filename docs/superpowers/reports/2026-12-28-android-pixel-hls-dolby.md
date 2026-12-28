# Pixel 6 Pro 同一动态范围下的 HLS Dolby 选档隔离

2026-12-28，Pixel 6 Pro，Android 16 / API 36，CP1A.260405.005。基线 `64620cbb`。本轮只增加同为 PQ 的不同编码配置场景。未重跑上轮的 SDR/PQ、断网、DASH 或其他已通过的播放场景。

## 问题与修复

[原先的过滤条件](2026-12-28-android-pixel-abr.md)只看 VIDEO-RANGE。普通 HEVC PQ 与 Dolby Vision 可以同时声明 PQ，且 Media3 在处理 SUPPLEMENTAL-CODECS 时可能替换原始编码或只留下基础编码。仅凭范围、解码器支持或分辨率无法区分这些路径。上轮报告 SHA-256 为 `46102a9f09a8ba14e11352b9a0b16ec08e65d5f3ef54c9cee49969ff63c706ee`。

[清单过滤](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlHlsVideoRange.kt)沿用首个非快进预览档位作为基准。在预读之前，结合原始声明、变量替换和 Media3 实际保留的编码，比较动态范围、Dolby 编码家族、Profile、直接或补充声明方式和兼容标记。同一家族不同 Level 可继续参与选档，仍由解码策略判断是否支持。无法确认 Dolby 声明或只剩基础编码时排除该候选，主档本身有歧义时拒绝播放。保留[原生渲染器](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlOutputRenderersFactory.kt)对显示器、完整解码路径和 Profile 7 的限制。

## 真机 Release 播放

[主清单](evidence/2026-12-28-android-pixel-hls-dolby/master.m3u8)四个变体均为 PQ。允许的两档是 414 和 764 kbps HEVC Main 10，FFprobe 确认 BT.2020 和 SMPTE ST 2084。另两条子清单分别声明直接 Profile 5、补充 Profile 8（db1p），指向低档合成样片的副本。请求其中任一条即失败。它们只用来检查选档，未播放真实 Dolby 码流，未验证 FEL 重建、色调映射或屏幕输出。

沿用[预先登记的判据](evidence/2026-12-28-android-pixel-hls-dolby/gate.json)和[短暂回升曲线](../../../tool/playback_network/android_abr_oscillation.json)。1 倍速低延迟自动模式，应用静音，USB 回环服务。基线 APK 与上轮最终包相同，修复包 DEX 变化，Dart AOT 和原生共享库一致。两次为不同版本各一次冷启动。

| 结果 | 基线 | 修复 |
|---|---:|---:|
| 不兼容子清单请求 | 1 次，Profile 8 | 0 |
| 选中轨与画面不匹配记录 | 68 | 0 |
| 视频请求档位切换次数 | 6 | 2 |
| 可见采样 | 156 | 156 |
| 再缓冲次数 | 0 | 0 |

修复后请求、选中轨通知和画面均为高 → 低 → 高，四次带宽脉冲都命中。首次采到低档和恢复高档的播放位置分别为 3.929 秒和 35.942 秒，40.076 秒结束。测试包已卸载，端口映射已移除。首次恢复高档较晚，本轮不据此判断恢复时延达标或长期稳定性。

## 清单解析与离线检查

- [Pixel 原生测试](../../../packages/yl_player_android/android/src/androidTest/kotlin/dev/ylplayer/yl_player_android/YlHlsDolbyInstrumentedTest.kt)经实际 Media3 清单入口检查三类主档。Profile 5 保留同配置不同级别并排除 7、8 和普通 HEVC。补充 Profile 8 排除不兼容标记、普通 HEVC 及 Profile 5。普通 PQ 排除直接和补充 Dolby。旧版 0/3，首版修复因 Android 正则引擎要求转义变量右括号而初始化失败，修正后 3/3。三轮结果均保留。
- [四条新增 JVM 测试](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlHlsVideoRangeTest.kt)通过，覆盖无范围声明时的变量和编码家族、同 Profile 不同兼容标记及声明方式、仅保留基础层的错误和歧义候选。Release 库及独立 APK 构建成功。
- [采集记录](evidence/2026-12-28-android-pixel-hls-dolby/capture.json)、[逐场请求与事件](evidence/2026-12-28-android-pixel-hls-dolby/observations.jsonl.gz)、[复核结果](evidence/2026-12-28-android-pixel-hls-dolby/results.json)。结果 SHA-256 为 `87063184031306d074f745d2b64e0111b104f01c69ab870d1e5e50bbd697a20a`。[样片生成脚本](evidence/2026-12-28-android-pixel-hls-dolby/fixture.py)使用 FFmpeg 9.0.2 和本地 40 秒 ABR 素材目录，第二个参数指定新输出目录。以归档摘要核对实际输入。

## Android CAP-ABR 证据范围

| 要求 | 证据 |
|---|---|
| 弱网保持固定档、独立上限与移除档位后的自动回退 | [电视固定与上限](2026-12-26-android-mitv-ladder.md)、[有线和无线交接](2026-12-26-android-mitv-abr-handoff.md) |
| 轨道能力和跨段档位身份 | [内存与解码能力变化](2026-12-22-android-memory-decoder.md)、[同分辨率不同编码与码率](2026-12-26-android-mitv-dash-identity.md) |
| 断流恢复、交接及码率振荡 | [受限档电视](2026-12-26-android-mitv-abr-oscillation.md)、[OPPO 极弱网](2026-12-28-android-oppo-refill-tail.md)、[DASH 交接](2026-12-28-android-oppo-dash-handoff.md)、[标准档荣耀](2026-12-28-android-honor-abr.md)、[高性能档 Pixel](2026-12-28-android-pixel-abr.md) |
| 动态范围和 Dolby 选档兼容性 | [SDR/PQ](2026-12-28-android-pixel-abr.md)、本轮同 PQ 直接与补充声明隔离，依据 [PD-02](../../adr/0008-compatible-quality-and-subtitle-failure-isolation.md) |

[候选验收声明](evidence/2026-12-28-android-pixel-hls-dolby/android-cap-abr.json)汇总跨版本真机记录。相对上一轮，本次产品改动仅限 HLS 主清单，未修改 DASH、带宽测量、缓冲、渲染和网络重试逻辑。历史场景未在最终包重跑。[候选源码](evidence/2026-12-28-android-pixel-hls-dolby/source.json)按发布工具的范围生成，取 `64620cbb` 加本轮清单过滤及原生测试文件，排除并行的 Apple 工作区改动。

运行 `python3 -B docs/superpowers/reports/evidence/2026-12-28-android-pixel-hls-dolby/check_acceptance.py` 可复核播放结果和候选声明。候选源码 `9bc29e36` 与统一冻结源码 `a1078e89` 不同。台账登记实现完成，正式通过状态须在统一源码上复核后更新。保留其他 54 项原有声明和发布检查条件。
