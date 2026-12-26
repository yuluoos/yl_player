# 小米电视弱网高档预读与音视频分片交付

2026-12-26，MiTV-MTTP0，固件 2872，Android 9 / API 28，armeabi-v7a Release。代码起点 `cb89d07b`。使用[上轮](2026-12-26-android-mitv-abr-tail.md)的 tailOne DASH 和 tailThree HLS 归档对照，原报告 SHA-256 为 `8efe95b7cb4a72d285d7344ff581242782b19975220174d5643032d43de1c043`。仅运行未通过的两个极端弱网限档用例。

[结果摘要](evidence/2026-12-26-android-mitv-abr-pace/results.json) · [采样和分片请求](evidence/2026-12-26-android-mitv-abr-pace/observations.jsonl.gz)。结果文件 SHA-256 为 `97bf3ed7a123256cd941e55b99cc900d959ef3cfb7e6f1e4b32abb870b47b134`。

## 测量

沿用相同的 40 秒样片、[weak-drain-refill-v1](../../../tool/playback_network/android_refill_diagnostics.json) 和[验收规则](../../../tool/decoder_probe/android_budget/verify_refill.py)。从首次请求算起，第 3 秒降至 65,000 字节/秒，第 7 至 24 秒音视频共享 34,000 字节/秒，期间第 11、19 秒起各断网 1.2 秒。按播放位置约 2 秒限档，16 秒固定低档，22 秒恢复自动并清除上限。电视有线连接，ADB 回环，应用内静音。每次核对安装前及卸载后均无测试包。各版同协议仅测一次，不能排除服务端调度和起播时点差异。

高档预读统计首个低档初始化之前开始的高档媒体请求。首段后为其中第 2 段及以后写出的字节，降速后为上述高档请求在服务端第 3 秒后写出的字节。重叠时间从低档初始化开始算到旧高档请求结束。限档后低档统计到第 24 秒的去重视频字节。

| 版本 | 协议 | 高档片数 | 首段后字节 | 降速后字节 | 重叠 ms | 低档字节 | 服务端额外休眠 ms |
|---|---|---:|---:|---:|---:|---:|---:|
| 上轮 | DASH | 8 | 199,980 | 68,293 | 779 | 344,545 | 2716 |
| 上轮 | HLS | 9 | 225,411 | 23,383 | 0 | 343,521 | 4285 |
| pacePair | DASH | 7 | 131,687 | 57,718 | 18 | 325,089 | 2551 |
| pacePair | HLS | 8 | 199,980 | 68,293 | 0 | 335,329 | 2505 |
| paceDrain | DASH | 6 | 70,897 | 45,466 | 1002 | 309,416 | 2391 |
| paceDrain | HLS | 6 | 70,897 | 45,466 | 0 | 322,017 | 2392 |
| paceLead | DASH | 6 | 70,897 | 0 | 0 | 317,608 | 3111 |
| paceLead | HLS | 7 | 131,687 | 0 | 0 | 351,072 | 2391 |
| paceReady | DASH | 7 | 131,687 | 0 | 0 | 344,928 | 2525 |
| paceReady | HLS | 7 | 131,687 | 0 | 0 | 366,432 | 2390 |

分片时差按样片第 8 至 20 秒内 12 对同序号独立音视频分片计算。取对应低档视频和音频正文在服务端首次完整写完的时刻，统计差值绝对值，含断点续传，不含初始化文件及各段单独的音频尾包。该指标反映请求调度，不能代表解码后的音画同步误差。两次恢复交付用时从断网结束到首个续完或新完成的低档视频及配对音频均写完。中途停顿按媒体位置 4 至 22 秒计。时间单位为毫秒。

| 版本 | 协议 | 平均时差 | 最大时差 | 两次恢复交付 | 中途次数 | 整场等待 | 首次观察到停顿的位置 |
|---|---|---:|---:|---:|---:|---:|---|
| 上轮 | DASH | 1392 | 3876 | 620 / 1215 | 2 | 5687 | 10776, 15114 |
| 上轮 | HLS | 1967 | 4679 | 1281 / 1063 | 1 | 6012 | 11123 |
| pacePair | DASH | 542 | 2491 | 621 / 1851 | 2 | 6077 | 10778, 14860 |
| pacePair | HLS | 1402 | 3833 | 1225 / 1666 | 1 | 6021 | 10066 |
| paceDrain | DASH | 388 | 848 | 1842 / 1453 | 2 | 6517 | 9870, 16015 |
| paceDrain | HLS | 682 | 2574 | 1276 / 610 | 1 | 6016 | 9962 |
| paceLead | DASH | 551 | 2488 | 1536 / 1032 | 1 | 6005 | 9867 |
| paceLead | HLS | 694 | 2588 | 1279 / 619 | 1 | 6008 | 11024 |
| paceReady | DASH | 589 | 2527 | 1676 / 1041 | 1 | 5222 | 10858 |
| paceReady | HLS | 602 | 2549 | 802 / 1291 | 1 | 5921 | 11534 |

## 变更和取舍

[播放器入口](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlMedia3Core.kt)沿用 MiTV-MTTP0 API 28、托管网络、默认短缓冲且非 DRM 的条件。[媒体源](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlMediaSourceFactory.kt)将调度器传给 HLS 及 [DASH 分段源](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlDashProgramMediaSource.kt)。保持原有重试次数和退避、字节上限、播放速度、音轨和清晰度限制。

- pacePair 在[加载控制](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlAdaptiveLoadControl.kt)里限制启动阶段的额外高档预读。第一次实现只在可播时长达到 5 秒时保持暂停预读，队列略低于 5 秒便可能又发出一个高档请求。DASH 降速后仍写出 57,718 字节高档视频，HLS 写出 68,293 字节。
- paceDrain 允许队列先消耗一部分，但只等播放半秒就停止追加高档视频。两种协议都在降速后重新请求了一片 45,466 字节的高档视频。这版还让 HLS 含元数据或字幕组的主视频轨参与调度，并在最低档慢速回填时识别停顿前后两秒内的连接中断重试。跨段加载仍以原始停顿时间为准，最多保护到第 6 秒，不覆盖切档时的队列重置。
- paceLead 以整个窗口的播放位置计算启动进度，包含 DASH 负的段内预读位置。正常速度播放达到 1 秒且队列已有至少 4 秒时，停止追加高档分片。队列低于 3 秒或首次填充后达到 2 秒期限就退出。DASH 允许剩余不超过 100 毫秒的音频尾包与最后一个视频分片并行，避免尾包拖延下段初始化。
- [音视频调度](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlPairedLoaderFactory.kt)只在最低档受限、静态点播、正常速度且有独立音视频加载器时暂缓新音频请求。要求视频仍在加载、音频缓冲末端领先视频超过 300 毫秒且距离播放位置超过 500 毫秒。已在传输的音频不会被取消。由 Media3 维护缓冲位置、完成通知和流结束状态。
- 保留 paceReady。首次慢速回填若伴随连接中断重试，已等待 4 至 6 秒时，用实际可播时长判断能否提前恢复。要求可播时长至少达到已等待时间的 75%，且达到 3.75 秒。没有延长原有的首次保护上限，常规起播下限和内存保护仍生效。

## 发布判定

最终版本的两场播放均完成，恢复高档后未再降档，同一路径重复媒体正文均为零。降速后高档正文和高低档请求重叠均为零。首段以后仍各预读了 131,687 字节高档视频，均在首次降速之前写出。DASH 中途停顿从两次变为一次，累计等待减少 465 毫秒。HLS 仍为一次，等待减少 91 毫秒，差值很小。每个协议都只有一次最终版观测，无法据此确定稳定收益。

平均时差的缩小没有保证每次断网后都更早拿到可播内容。DASH 第一次恢复配对用时由 620 增至 1,676 毫秒，HLS 第二次由 1,063 增至 1,291 毫秒。限速、断网时已经传完的正文量和当前片的大小都会影响该指标。下一步优先减少第一轮断网后未传完的低档正文和跨段初始化等待。保留 4 至 22 秒零中途缓冲要求，两条最终用例仍报 `refill underrun`，CAP-ABR 继续阻塞发布。

[分片测量复核脚本](evidence/2026-12-26-android-mitv-abr-pace/verify.py)已核对本轮 8 场的 2,928 条原始记录及上轮两场对照。可以用 Python 3.10 或更高版本离线复核。7 条新增 JVM 用例均已通过，覆盖[加载器协调和片尾例外](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlPairedLoaderFactoryTest.kt)以及[预读、断网和回填阈值](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlSpeedLoadControlTest.kt)。
