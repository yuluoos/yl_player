# OPPO 多段 DASH 深预读后恢复高档画质

2026-12-28，OPPO CPH2065，Android 12 / API 31，CPH2065_11_F.69，arm64-v8a。代码基线 `56355642`。沿用[上轮交接报告](2026-12-28-android-oppo-dash-handoff.md)的 `dashresume` 深预读记录，原报告 SHA-256 为 `c1d4a4260ea8d0a849d27629642ccff507a9634cbcb5e70b4479921f7664da37`。本轮只在真机上新增一次 `hdpace` 深预读播放。

## 问题与调整

上轮解除限档后，服务器在首次 GET 后 26.583 至 27.031 秒内收到了覆盖播放位置 32 至 36 秒的四个低档请求。低档时允许在 5 秒常规目标外再预读 5 秒，短时间内能填满队列。升档需要持续的带宽证据，瞬时突发无法完成确认。随后即使升档，已下载的低档视频仍会按顺序播出。

[选档器](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlFixedVideoTrackSelector.kt)提供最近一次高档带宽判定是否仍在两秒确认窗口内的状态。[预读控制](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlAdaptiveLoadControl.kt)只在已启用协调策略的双档多段 DASH 点播、正常速度、自动低档播放且未再缓冲时使用此状态。确认期间额外储备由 5 秒回到常规重试的 2 秒，带宽不足或确认超时可重新使用低档储备。保留已有队列、升档判据及字节上限。进行中的下载可以使缓冲超过目标。此次取舍是短暂减少对再次断网的储备，其他启用该策略的设备未复测。

## 单场对照

沿用[深预读曲线](evidence/2026-12-28-android-oppo-dash-handoff/deep.json)与[同一批分片](evidence/2026-12-26-android-mitv-abr-oscillation/media.sha256)。独立 Flutter Release 应用静音播放回环服务的 40 秒点播。低档为 320×180，高档为 640×360。首次 GET 后 11、19 秒各断开 1.2 秒，20.2 秒起提供 135000 B/s，24 秒恢复到 500000 B/s，32 至 38 秒再次降至 145000 B/s。两次记录中，覆盖播放位置 24 至 28 秒的四个低档分片都在服务器第 24 秒之前交付完毕。

本轮专项以最后至少五个连续一秒视频分片为高档、最迟在播放位置 35.5 秒采到高档画面为目标，同时要求原交付检查通过、无再缓冲、无升档后回落。画面采样须处于自动播放，宽度和所选轨道一致，且有画面特征。该目标仅用于这个样片。服务器时间与播放位置分别计量。

| 指标 | 上轮记录 | 本轮真机 |
|---|---:|---:|
| 解除限档的播放位置 ms | 22266 | 22307 |
| 解限后首次采到的缓冲 ms | 6603 | 5537 |
| 解限后峰值缓冲 ms | 10820 | 8289 |
| 恢复期首个高档媒体请求，首次 GET 后 ms | 32654 | 27648 |
| 首次采到高档画面的播放位置 ms | 38954 | 33995 |
| 从解限到高档画面的播放进度差 ms | 16688 | 11688 |
| 片尾连续高档分片秒数 | 1 | 6 |
| 末八秒不同高档画面特征数 | 5 | 26 |
| 全程再缓冲次数、累计等待 ms | 0、0 | 0、0 |
| 重复媒体字节、重复初始化字节、跨档重叠片数 | 0、0、0 | 0、0、0 |
| 升档后回落次数 | 0 | 0 |
| 传输正文总字节 | 1533893 | 1661047 |

本轮从播放位置 34 秒对应的分片起持续请求高档，传输量随高档占比增加。两次解限时的预读深度相差 1066 ms，单场对照不能把全部时间差归因于代码变动。未重播已通过的交付场景、旧包或 HLS。CAP-ABR 仍缺手机全自动码率振荡与其他设备档位验收。

## 复核

- Android Release 构建和[新增单测](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlSpeedLoadControlTest.kt) `dashUpgradePacesLowLookaheadOnlyWhileHigherTierFits` 通过，覆盖预读边界、失去带宽、再缓冲和超时后重新确认。
- [构建记录](evidence/2026-12-28-android-oppo-dash-upgrade/capture.json)和[原始记录](evidence/2026-12-28-android-oppo-dash-upgrade/observations.jsonl.gz)保留包摘要、播放事件、服务端请求和清理回执。已核对临时应用卸载、ADB 转发移除。
- 运行 `python3 -B docs/superpowers/reports/evidence/2026-12-28-android-oppo-dash-upgrade/verify.py` 可用两次记录复算[指标](evidence/2026-12-28-android-oppo-dash-upgrade/results.json)。结果 SHA-256 为 `9034bbd286a8624a1facd9f5f444da77a615f317cf16b03eabeedbe23d451bc3`。
