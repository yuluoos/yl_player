# OPPO 全自动 HLS 与 DASH 码率振荡验收

2026-12-28，OPPO CPH2065，Android 12 / API 31，CPH2065_11_F.69，arm64-v8a，Flutter Release。基线 `3a542abb`。**四场均有通过记录。** 首轮三场通过，修复后只复测 DASH 短暂降速。保留失败记录，未重播其他轨迹或电视场景。

## 范围和判据

播放前将[电视专项判据](evidence/2026-12-26-android-mitv-abr-oscillation/gate.json)的设备范围和基线替换为本机信息，得到[手机判据](evidence/2026-12-28-android-oppo-abr-oscillation/gate.json)，SHA-256 为 `a30c0bf8bc504d33b5fa951020acf599753013e9da1f272c1f5640b50da346ea`。顺序与通过条件不变。使用[相同的两条轨迹](../../../tool/playback_network/android_abr_oscillation.json)、[应用入口](evidence/2026-12-26-android-mitv-abr-oscillation/oscillation.dart.template)、[40 秒媒体](evidence/2026-12-26-android-mitv-abr-oscillation/media.sha256)和[判定工具](../../../tool/playback_network/android_abr_oscillation.py)。HTTP 记录沿用工具要求的 `mitv-abr-` 前缀，设备与构建以本轮安装回执和 APK 摘要区分。

每场冷启动独立应用进程，常速、低延迟缓冲、自动选档，应用内静音。每场单独启动本机回环服务，由首次 GET 开始计时，3.5 秒时从 500000 降到 60000 B/s。短暂回升场有四次 750 ms 的加速，20 秒起稳定恢复。短暂降速场 13.5 秒起恢复，随后有四次 1 秒降速。每场至少两次脉冲须实际交付视频数据。

按完整视频请求起始时刻、播放中选中轨通知、可见播放采样分别合并连续同档记录。三路都须恰好高 → 低 → 高，40 个媒体秒全部覆盖，全程零再缓冲，选中码率与宽度一致。HLS 为 764 和 414 kbps，DASH 为 700 和 350 kbps。两档画面宽度为 640 和 320。

## 真机记录

| 构建 | 场景 | 请求 / 通知 / 采样切换次数 | 通知变化位置（媒体 ms） | 命中脉冲 | 可见采样 | 等待 ms | 结果 |
|---|---|---|---|---|---:|---:|---|
| oscbase | HLS 短暂回升 | 2 / 2 / 2 | 2989 → 32942 | 4/4 | 157 | 0 | 通过 |
| oscbase | DASH 短暂回升 | 2 / 2 / 2 | 4041 → 29948 | 3/4 | 153 | 0 | 通过 |
| oscbase | DASH 短暂降速 | 4 / 4 / 4 | 4035 → 25944 → 28033 → 30936 | 4/4 | 152 | 0 | 失败 |
| oscbase | HLS 短暂降速 | 2 / 2 / 2 | 2938 → 25948 | 4/4 | 157 | 0 | 通过 |
| oscinit | DASH 短暂降速 | 2 / 2 / 2 | 4036 → 25944 | 4/4 | 152 | 0 | 通过 |

各场均完成播放，轨道与画面宽度不匹配次数为零。所有场次的首个低档请求在首次 GET 后 1.08 至 1.21 秒，早于首次限速。弱网期间继续请求低档，恢复后再请求高档。本次能验证扰动期间和恢复后的切换稳定性，不能据此测算首次降速的响应时间。HLS 两场各有 42 个完整视频请求覆盖 40 个媒体秒，切档处存在跨档重取。此项没有纳入原振荡判据。

## DASH 跨段修复

两次短暂降速均在第 20.5 秒的降速期间传输第 7 段最后一片高档视频，耗时约 1.17 秒。以下段号从 1 开始。首轮在服务端约 21.66 秒请求第 8 段高档初始化，21.72 秒又请求低档初始化，随后三片走低档。修复后仍在 21.66 秒请求高档初始化，21.72 秒直接请求高档首片，该段四片均为高档。

[新增单测](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlVideoSelectionPolicyTest.kt)在旧代码中复现了同一空队列、同一段首、带宽估计 460 kbps 时，初始化选高档，首片却选低档。原逻辑在第一次决策时就用完了一次临界带宽容错。手机请求没有直接记录播放器的内部带宽估计，单测数值仅用于复现。

[选档器](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlFixedVideoTrackSelector.kt)让相同的 DASH 段首在初始化和首片决策时共用一次容错。每次仍检查带宽、缓冲和相邻档位，离开该段首、发生跳变或变速时清除记录。单测修复后通过，验证持续低速时第二片仍可降档，带宽或缓冲不足时首片也可降档。Android Release 构建通过。

## 证据与剩余范围

- [采集清单](evidence/2026-12-28-android-oppo-abr-oscillation/capture.json)及[五次播放事件与 HTTP 记录](evidence/2026-12-28-android-oppo-abr-oscillation/observations.jsonl.gz)均保留。两次安装前、卸载后均未发现测试包，已清除本轮反向端口转发。
- 运行 `python3 -B docs/superpowers/reports/evidence/2026-12-28-android-oppo-abr-oscillation/verify.py` 可核对判据、素材、请求和播放器事件，并检查后续构建只测未通过场次。[计算结果](evidence/2026-12-28-android-oppo-abr-oscillation/results.json) SHA-256 为 `b48c8e2888bd7575369c8dd12a78ce4b35461e39a2296d5f679e1740a184bd5a`。
- [上轮 DASH 深预读报告](2026-12-28-android-oppo-dash-upgrade.md) SHA-256 为 `5f8aa34313671dd1114ab3ef84b6d08e6f0397def77eb5f15b0be54cffdd8225`。本轮只补齐该手机的全自动振荡专项。每场一次通过，来自两个构建，无法证明同一最终包的全量回归或长期分布。CAP-ABR 尚需其他设备档位验收。
