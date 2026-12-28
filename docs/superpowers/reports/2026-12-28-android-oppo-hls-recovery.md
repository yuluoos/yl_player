# OPPO HLS 去重后的高档画质恢复

2026-12-28，OPPO CPH2065，Android 12 / API 31，CPH2065_11_F.69，arm64-v8a。代码基线 `78da8a7a`。沿用[前次切档去重报告](2026-12-28-android-oppo-hls-overlap.md)中的 `hlscut` 请求和事件，报告 SHA-256 为 `4151b17d0e25eb89b22eb76419c90a3182b4ea3fc86bded4f453631ec8599f49`。本轮只对恢复变慢的两条 HLS 轨迹做专项验证，未重播原包、DASH 或已经通过本次专项的场景。

## 目标和结果

沿用相同的 [40 秒自有媒体](evidence/2026-12-26-android-mitv-abr-oscillation/media.sha256)、[两条网络曲线](../../../tool/playback_network/android_abr_oscillation.json)、[自动选档判据](evidence/2026-12-28-android-oppo-abr-oscillation/gate.json)和[逐秒查重](evidence/2026-12-28-android-oppo-hls-overlap/verify.py)。独立 Flutter Release 测试应用静音播放 USB 回环服务的两档点播。高档为 640×360，低档为 320×180。

对照组恢复前已有约 10 秒低档队列。两条轨迹的首次高档分片分别从第 36、28 秒开始，均错过了前一个相隔 4 秒的对齐重启点。播放前确定本次目标为分别从媒体第 32、24 秒或更早恢复高档，选中轨通知和带画面特征的播放采样允许最多 500 ms 偏差。全程零再缓冲，三路记录均只切换高 → 低 → 高，40 个视频秒各有且仅有一次分片正文传输。该目标仅用于本样片。

| 轨迹 | 对照高档画面 ms | 本轮高档画面 ms | 提前 ms | 高档起始分片 s | 视频正文请求 | 额外回落 | 再缓冲 ms |
|---|---:|---:|---:|---:|---:|---:|---:|
| 短暂回升 | 35940 | 32035 | 3905 | 32 | 40 | 0 | 0 |
| 短暂降速 | 28007 | 24001 | 4006 | 24 | 40 | 0 | 0 |

表中时间为播放位置。两次通过记录各有 157 个有效可见采样，宽度与选中码率均匹配，分别命中 3 和 4 次带宽脉冲。视频正文分别由 1219608 和 1414656 字节增至 1317132 和 1512180 字节，两场各多播 4 秒高档视频。首个高档请求在服务器首次 GET 后分别为 26813、18607 ms，对照为 26624、18603 ms。改善来自少排队低档视频，服务器首次 GET 时钟与播放时钟分开计算。

## 修复和代价

- [预读控制](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlAdaptiveLoadControl.kt)在已启用双档协调策略的常速 HLS 自动低档点播中保留起播储备。常规播放目标为 5 秒，观察到对齐切点、播放已过起播期且低档储备达到 10 秒后，允许消耗现有队列，将新增预读目标调到 6 秒。未丢弃已下载的分片。再缓冲、储备跌破常规目标或相关队尾离开前方时退出该策略。代价是这段时间应对再次断网的储备减少。
- [切档判断](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlHlsSwitchTracker.kt)在缩短预读期间多看一个短分片，最多向前看三片且不超过三秒。降档无须等待切点。沿用严格的对齐检查和两秒升档带宽确认，空闲时间不能直接授权升档。
- [选档器](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlFixedVideoTrackSelector.kt)在缩短预读后已升高档、Media3 折减末片且剩余缓冲足以覆盖五个短分片时，允许沿用一次临界带宽容错。再次获得机会需高档带宽重新达标。低于带宽底线、储备不足、连续慢速仍可降档。

## 逐次记录

下表包含本轮全部 7 次播放。服务端额外等待为单个视频请求中累计实际休眠时间超出计划休眠时间的最大值，用于区分主机调度波动与配置的弱网曲线。没有用该指标剔除失败记录。

| 记录 | 场景 | 高档画面 ms | 视频正文请求 | 最大额外等待 ms | 结论 |
|---|---|---:|---:|---:|---|
| hlsrate | 短暂回升 | 31999 | 41 | 438 | 第 32 秒跨档重取 |
| hlsrate | 短暂降速 | 23935 | 41 | 438 | 第 24 秒跨档重取 |
| hlslead | 短暂回升 | 32035 | 40 | 220 | 通过，后续未重测 |
| hlslead | 短暂降速 | 36943 | 41 | 738 | 恢复晚，第 37 秒重取 |
| hlsquiet | 短暂降速 | 23950 | 41 | 282 | 第 28 秒回落，第 37 秒重取 |
| hlsbridge | 短暂降速 | 未恢复 | 40 | 494 | 首次恢复期交付过慢 |
| hlsverify | 短暂降速 | 24001 | 40 | 182 | 通过 |

`hlsrate` 先试 7 秒目标，带宽确认时已下载边界首片。改用 6 秒并扩大相邻切点查找范围后，`hlslead` 的短暂回升通过。短暂降速场因主机调度波动，用同一 APK 补测一次，标为 `hlsquiet`。此时第 27 秒高档视频传输耗时约 1.22 秒，仍有约 6 秒缓冲却回落。加入一次临界带宽保护后，`hlsbridge` 首次运行时，计划加速后的一片 33734 字节视频实际传输了约 1.45 秒，全片未恢复高档。保持其他任务运行，等待主机短时间计时连续 10 次稳定后，用同一 APK 补测为 `hlsverify`。两次补测不修改网络参数。通过和失败受主机调度影响，无法把差异全部归因于代码变化。

## 复核与范围

- Android Release 构建通过。新增的[预读和起播测试](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlSpeedLoadControlTest.kt)两条、[对齐切点测试](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlHlsSwitchTrackerTest.kt)一条和[恢复后降速保护测试](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlVideoSelectionPolicyTest.kt)一条均通过。前三条在 hlslead 验证，最后一条在 hlsbridge 验证。
- [采集清单与安装回执](evidence/2026-12-28-android-oppo-hls-recovery/capture.json)及[原始事件和分片请求](evidence/2026-12-28-android-oppo-hls-recovery/observations.jsonl.gz)保留失败及同包补测。每批安装前、卸载后均未检测到测试应用，ADB 转发已清除。
- 运行 `python3 -B docs/superpowers/reports/evidence/2026-12-28-android-oppo-hls-recovery/verify.py` 可核对同包摘要、重算新旧记录并检查后续只测未通过场次。[结果](evidence/2026-12-28-android-oppo-hls-recovery/results.json) SHA-256 为 `0b862dcaf6c9f225d3b4cab65d6b61a22217b304a3af43698e5500dfb3f3d797`。
- 两条通过记录来自不同构建，仅覆盖本机这两条受控轨迹。未证明同一最终包全量通过、其他设备表现或持续断网下的长期稳定性。CAP-ABR 仍需其他设备档位验收。
