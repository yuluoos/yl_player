# OPPO 全自动 HLS 切档跨档重取

2026-12-28，OPPO CPH2065，CPH2065_11_F.69，Android 12 / API 31，arm64-v8a。基线 `b1ee9b77`。本轮只播放两条仍有重取的 HLS 轨迹，各一次。[上轮真机报告](2026-12-28-android-oppo-abr-oscillation.md) SHA-256 为 `424763a2c59679244ff8ddefb16feb27c0baf942544defb1e9bd22496d5702bf`。直接使用其 `oscbase` 请求与事件作为对照，未重播原包或 DASH。

## 现象和处理

两场原有切档顺序均正确。按播放时间而非文件名核对媒体请求后，短暂回升场的第 3、33 秒和短暂降速场的第 3、26 秒各收到两档完整视频正文。这里按零起点标记分片开始秒。

样片的 HLS 清单未声明 `EXT-X-INDEPENDENT-SEGMENTS`。Media3 1.11.0 的 HlsChunkSource 在切换这类清单时按上一片起点定位，通常能保护依赖上一片的解码。样片每四秒有对齐的 `EXT-X-DISCONTINUITY` 与新的初始化文件，允许在新段开始时衔接。未修改媒体、清单、请求地址或服务端限速。

- [播放列表跟踪器](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlHlsSwitchTracker.kt)只在受支持双档点播中检查已完成的短尾片。要求两档时间原点、总时长、重启位置与不连续序号匹配，边界连续，且两边都更新初始化文件。排除缺失清单、加密、间隙、字节范围和分部等不满足条件的边界。
- [HLS 选档交接](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlHlsVideoHandoff.kt)仅在该边界发生切档时，为目标清单的本次播放查询提供可从下一片开始的快照。保留原清单和查找定位行为。普通切点仍走 Media3 原路径。该实现依赖 Media3 的选档和清单查询顺序，升级依赖时应复核。
- [自动选档器](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlFixedVideoTrackSelector.kt)继续累计带宽判断。如升档前方两片、两秒范围内有对齐的重启点，可等待该边界。降档不等待。两秒是每次选档检查的前瞻范围，不能直接当作画面恢复的时间上限。

## 同条件对照

独立 Flutter Release 应用静音播放本机回环服务的 [40 秒样片](evidence/2026-12-26-android-mitv-abr-oscillation/media.sha256)。沿用[两条带宽轨迹](../../../tool/playback_network/android_abr_oscillation.json)及[手机振荡判据](evidence/2026-12-28-android-oppo-abr-oscillation/gate.json)。新增条件为每个视频秒只能出现一个带正文的请求，部分正文也计入。视频正文总量不含清单、初始化文件及音频。

| 轨迹 | 构建 | 视频正文请求 | 两档重叠秒数 | 视频字节 | 降档 / 升档通知位置 ms | 再缓冲 ms |
|---|---|---:|---:|---:|---:|---:|
| 短暂回升 | oscbase | 42 | 2 | 1362995 | 2989 / 32942 | 0 |
| 短暂回升 | hlscut | 40 | 0 | 1219608 | 3942 / 35940 | 0 |
| 短暂降速 | oscbase | 42 | 2 | 1543739 | 2938 / 25948 | 0 |
| 短暂降速 | hlscut | 40 | 0 | 1414656 | 3953 / 27933 | 0 |

两场均正常播完，分片请求、选中轨通知、播放采样均为高 → 低 → 高，无额外回落或轨道与画面宽度不匹配。短暂回升命中四次脉冲，短暂降速命中三次。高档恢复通知分别晚 2998 和 1985 ms。视频正文合计减少 272470 字节，包含不同档位播放时长变化，不能全部计为去重节省量。

## 复核和边界

- Android Release 构建和[三个新增单测](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlHlsSwitchTrackerTest.kt)通过。覆盖单次快照、时间或序号错位、加密与不完整末片回退、升档等待范围及取消。
- [构建与安装回执](evidence/2026-12-28-android-oppo-hls-overlap/capture.json)和[原始请求及播放事件](evidence/2026-12-28-android-oppo-hls-overlap/observations.jsonl.gz)保留两场记录。已核对临时包卸载和 ADB 反向端口移除。
- 运行 `python3 -B docs/superpowers/reports/evidence/2026-12-28-android-oppo-hls-overlap/verify.py` 可从两批记录复算[结果](evidence/2026-12-28-android-oppo-hls-overlap/results.json)。结果 SHA-256 为 `000d94a9ae190dfc7ef3a483fd9abae8d203093399fae9960b6d7db9cc85569d`。
- 本次只覆盖该手机的受控短分片点播。未验证其他设备、直播或缺少对齐重启点的流能否减少重取。CAP-ABR 保留其他设备档位验收。
