# 小米电视断网续传与跨段初始化

2026-12-26，MiTV-MTTP0，固件 2872，Android 9 / API 28，armeabi-v7a Release。基线 `d4635662` 使用[上轮](2026-12-26-android-mitv-abr-pace.md)的 paceReady 记录。上轮报告 SHA-256 为 `97619c792c371b23c676546dc7f25c18ef1f489710eacfb1aff5a6fb9f962d60`。

[结果摘要](evidence/2026-12-26-android-mitv-abr-init/results.json) · [原始事件和请求](evidence/2026-12-26-android-mitv-abr-init/observations.jsonl.gz) · [离线复核](evidence/2026-12-26-android-mitv-abr-init/verify.py)。本轮摘要 SHA-256 为 `f28d5b29d2732dbddb0cf1b3e126887c9fd0a414714d184ff1cc0402ccfbcf38`。脚本用 Python 3.10 及以上版本直接运行。

## 方法

仅运行仍未通过的 HLS 与 DASH 双断网限档场景，未重测其他曲线。沿用同一份 40 秒样片、[weak-drain-refill-v1](../../../tool/playback_network/android_refill_diagnostics.json)、已编译播放探针和[验收规则](../../../tool/decoder_probe/android_budget/verify_refill.py)。电视通过有线 ADB 回环静音播放。逐包核对安装前及卸载后均无临时应用。每个版本同一协议运行一次，主机调度、网络降速时的队列余量和断网时未传完的字节都会影响实际结果。

以首次 GET 为零点，第 3 秒降至 65,000 字节/秒，第 7 至 24 秒音视频共享 34,000 字节/秒，期间第 11、19 秒各断开 1.2 秒。按播放位置约 2 秒限档，16 秒固定低档，22 秒恢复自动并清除上限。两次恢复各取网络恢复后最先完整写出的低档视频片，等到它和对应的音频片均在服务端写完。中途停顿按播放位置 4 至 22 秒计。额外休眠为每次请求实际比计划多休眠的时间之和，不能直接换算为播放停顿。表中时间单位均为毫秒。

| 版本 | 协议 | 第一次恢复 | 第二次恢复 | 两次合计 | 中途次数 | 整场等待 | 额外休眠 | 升档后回落次数 |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 上轮 | DASH | 1676 | 1041 | 2717 | 1 | 5222 | 2525 | 0 |
| 上轮 | HLS | 802 | 1291 | 2093 | 1 | 5921 | 2390 | 0 |
| spanHls | HLS | 1172 | 1089 | 2261 | 1 | 6010 | 4073 | 0 |
| spanDash | DASH | 681 | 2136 | 2817 | 1 | 6013 | 4374 | 0 |
| spanLead | DASH | 1158 | 743 | 1901 | 1 | 6003 | 4264 | 1 |
| spanLead | HLS | 1547 | 1355 | 2902 | 1 | 6016 | 4245 | 0 |
| spanBoth | DASH | 1572 | 798 | 2370 | 1 | 4772 | 2507 | 0 |
| spanBoth | HLS | 1891 | 1106 | 2997 | 1 | 6011 | 3350 | 0 |
| spanWindow | DASH | 1702 | 858 | 2560 | 1 | 4811 | 2460 | 0 |
| spanWindow | HLS | 1417 | 571 | 1988 | 1 | 4685 | 2262 | 0 |

跨段观察取样片第 8、12、16 秒三处。初始化等待从上一段最后的音视频均写完算到下一段两个初始化文件均写完，提前完成记零。若重复获取初始化文件，按最后一次完成计算。下一对交付从上一段末片视频完成计至新段首对音视频均完成，包含跨段调度和正文传输。重复初始化字节按整场初始化正文总量扣除各完整文件的唯一长度统计。

| 版本 | 协议 | 各次初始化等待 | 初始化等待合计 | 三次下一对交付合计 | 重复初始化字节 |
|---|---|---:|---:|---:|---:|
| 上轮 | DASH | 226 / 278 / 300 | 804 | 3541 | 0 |
| 上轮 | HLS | 226 / 250 / 1899 | 2375 | 4871 | 0 |
| spanHls | HLS | 272 / 321 / 269 | 862 | 3569 | 0 |
| spanDash | DASH | 0 / 0 / 0 | 0 | 3297 | 0 |
| spanLead | DASH | 0 / 0 / 0 | 0 | 3172 | 0 |
| spanLead | HLS | 192 / 262 / 278 | 732 | 3376 | 0 |
| spanBoth | DASH | 0 / 0 / 293 | 293 | 3070 | 1,590 |
| spanBoth | HLS | 0 / 0 / 267 | 267 | 3310 | 1,590 |
| spanWindow | DASH | 0 / 0 / 0 | 0 | 2940 | 0 |
| spanWindow | HLS | 0 / 0 / 0 | 0 | 2699 | 0 |

## 改动与取舍

[播放器入口](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlMedia3Core.kt)沿用 MiTV-MTTP0 API 28、托管网络、默认短缓冲且非 DRM 的范围。[音视频加载器](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlPairedLoaderFactory.kt)只在静态点播、正常速度、受限最低档、音视频独立加载时安排提前请求。保留原有重试预算、用户限档、播放和再缓冲阈值。

- spanHls 根据[独立音轨和已声明的跨段点](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlHlsVideoHandoff.kt)，允许最后不超过 100 毫秒的音频尾片与视频并行。样片的尾片只有约 10.7 毫秒。上轮三个边界的音视频初始化请求相差 202 至 245 毫秒，最终版相差 1 至 7 毫秒。
- spanDash 在尾片真正开始加载且视频已经排到段尾时，提前发出[相邻 DASH Period](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlDashProgramMediaSource.kt)的低档视频及音频初始化请求。要求时间连续、单音轨、两档视频的码率、尺寸和媒体类型不变，目标初始化文件为单一基址的完整资源。
- spanLead 尝试在启动阶段多预读音频。DASH 恢复后在播放位置约 38 秒再次回落，HLS 两次恢复用时均增加。已撤掉这项尝试。
- spanBoth 将相同的请求交接方式用于 [HLS](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlHlsInitPlan.kt)。仅选择双档加单独音轨的 VOD 清单，按两条轨道上对齐的断点取新 MAP，跳过加密、缺片、未变化或按范围加载的 MAP。最后一次跨段时，2 秒的交接时限不足，两场各重取 1,590 字节。
- 最终版 spanWindow 将[未接手请求](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlInitCalls.kt)的有效期延至 4 秒，重复准备不会续期。第三个边界的两份初始化文件比前段视频早约 2.35 秒传完，两场均未重取。[媒体源](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlMediaSourceFactory.kt)要求没有自定义请求头和凭据。仅提前打开一对同源、无查询串、无用户信息和片段标识的 URL。相同 URL 和请求头的 GET 只能接手一次，已取消的请求不复用。沿用托管网络的重试、校验和字节计数，不缓存正文。定位或切换后，提前请求的流量可能未被使用，未接手的请求到期或释放时取消。

## 剩余阻塞

最终版两场均播完，恢复高档后没有再次降档。同一路径重复媒体正文和重复初始化字节均为零。三个跨段点的服务端初始化等待均为零，仍有下一对媒体正文的传输时间。两次断网后首对交付合计，HLS 减少 105 毫秒，DASH 减少 157 毫秒。两次恢复的方向不同，且个别版本的额外休眠超过 4 秒，不能据此推断稳定收益。

第一次断网时，HLS 第 2 号段第 4 片低档视频只传完 9,216 字节，上轮已传完 25,600 字节。恢复后还需传 24,518 字节，上轮只剩 8,134 字节。首对交付慢了 615 毫秒。DASH 同一片两轮均还需传 29,638 字节，首对交付慢了 26 毫秒。第二次恢复后，HLS 和 DASH 首对交付分别快了 720 和 183 毫秒。两次恢复取到的分片可能不同，逐片路径见摘要中的 `resumes`。

HLS 在播放位置 10,941 毫秒停顿，DASH 在 10,869 毫秒停顿。整场等待分别减少 1,236 和 411 毫秒，但两场仍报 `refill underrun`。保留播放位置 4 至 22 秒零中途缓冲的验收要求，CAP-ABR 继续阻塞发布。后续优先检查限档时第二段已预读的高档视频与同位置低档重载对首次断网前可播余量的影响，不能用延迟执行用户限档换取通过。

本轮 8 场共 2,928 条记录及上轮 2 场对照可离线复核。6 条新增 JVM 用例按改动增量通过，覆盖[尾片和边界](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlPairedLoaderFactoryTest.kt)、[清单选择](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlHlsInitPlanTest.kt)与[单次交接、过期和取消](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlInitCallsTest.kt)。未重复运行已通过的电视场景。
