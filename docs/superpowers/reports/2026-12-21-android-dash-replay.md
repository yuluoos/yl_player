# Android 多 Period 片尾回拖与重播

荣耀 STF-AL00（Android 9，API 28，arm64）实测。基线 `7b811674` 的 26 项 Flutter 测试有 6 项失败，修复后原组 26/26、新组合所在组 16/16 均通过。原生仪器测试 10/10，Android JVM 806/806。本轮按[支持矩阵](../../platform-support.md)中已准入的明文静态 DASH 范围完成 Android CAP-PERIOD，保留 CAP-DASH、CAP-SUB、REG-DEC 等独立验收。

## 故障与修复

空隙、重叠、中段时长推导、AVC 转 HEVC、分辨率变化和新增音轨都能正常播到片尾。回拖至 500 ms 并播放后，六例均在 `dash_program_periods_test.dart` 第 218 行超时，15 秒内没有观察到播放状态进入 650 至 1500 ms 的窗口。单段对照正常。

临时诊断包在空隙、跨编码和分辨率变化三例重现。回拖时协调器已解除完成标记，Media3 也已进入缓冲，但新 Period 的轨道回调先于播放状态回调。播放器此时用旧的完成状态发布新位置，协调器再次锁定在 500 ms。原生单测模拟这个顺序，在旧实现中读到了 COMPLETED。

现在只有活动播放器接受片尾回拖时，才在调用 Media3 前将旧完成状态改为缓冲。定位到片尾及更远位置仍直接返回，回拖不会请求播放或抢占音频焦点。原超时、进度断言和同步门槛均保留。新增组合用例从 HEVC 片尾回到暂停的 AVC 画面，手动播放后穿过 500 ms 的空隙，恢复 HEVC 并再次完成。

## CAP-PERIOD 核对

| 需求 | 本轮真机和原生回归 |
| --- | --- |
| 时间轴与边界 | 独立音视频偏移、分数微秒、端点裁剪、可推导中段时长、空隙及重叠通过。48 kHz PCM 的 3.5 秒裁剪、7 秒重叠和 3 秒跨编码节目分别提交 168000、336000、144000 帧。另验前中后静音、AAC 包内定位。 |
| 编码、分辨率及 PD-01 | 同编码和跨编码自然续播。固定 AVC 缺失时报告 trackUnavailable，可固定 HEVC，往返定位后重新核对选择。JVM 覆盖固定身份、预读及旧回调隔离。 |
| 音轨和字幕 | 新增、重排及显式选中音轨消失，主音轨与解说切换后在 3500、1000、4500 ms 往返。WebVTT、TTML、wvtt、stpp 跨段定位与关闭共 24 次像素检查，另有前中后 3 种视频空缺下的黑底字幕。 |
| 取消、重开及恢复 | HEVC 请求延迟时分别停止和加载新节目，旧会话拒绝播放，无迟到事件。前后台恢复保留音轨，真实输出依次为 320 宽 AVC、640 宽 HEVC、恢复后 HEVC、回拖 AVC、再跨段 HEVC。 |
| 续播间隔与音画同步 | 沿用[冻结门槛](../../../tool/dash_timeline/joint_acceptance.json)和原采集方法，五组各三轮，1516 帧全部匹配 AudioTrack 时钟。绝对偏差最大 42.976 ms，跨段输出额外间隙最大 69.871281 ms，限值分别为 70 和 100 ms。 |

复核了 [P01 准入范围](2026-09-26-remaining-01-dash.md)、[OPPO API 31 节目](evidence/2026-12-03-android-cph2065/period-view.json)及[音轨和拖动](evidence/2026-12-03-android-cph2065/dash-audio-diagnostics.json)、[小米电视 API 28 修复后的两批切换](2026-11-22-android-mitv-dash-codec-handoff.md)、[电视签名宿主](evidence/2026-12-02-android-mitv-remaining-sweep/dash.json)和[同机解码器恢复](2026-12-21-android-dash-recovery.md)。本次新增荣耀的完整节目回归及跨编码与空隙叠加场景。其他设备沿用历史记录。本轮只在荣耀重测，未验证物理屏幕与扬声器之间的延迟，API 28 解码器分类仍为 UNKNOWN。

## 复测入口与范围

使用隔离的 Flutter Debug 宿主，应用内静音，本地样片和回环服务。依次执行 example 下的 `dash_program_periods`、`dash_program_cancellation`、`dash_candidate_playback`、`android_dash_segment_base`，以及 `android_dash_playback`、`android_audio_tracks`、`dash_subtitle_composition`、`dash_video_gap_subtitle` 集成测试。原生执行 YlDashLifecycleInstrumentedTest、YlDashPcmInstrumentedTest、YlDashJointInstrumentedTest。JVM 首轮缺少独立 RTMP 服务跳过 3 项，使用已校验的 MediaMTX 在回环地址重跑全套，零跳过。两套临时测试包均已移除。

隔离目录内的 PCM 测试增加静音设置，Flutter 离线解析涉及 7 个依赖条目和 4 份分析配置差异，详见[测试记录](evidence/2026-12-21-android-dash-replay/results.json)。仓库依赖与构建配置未改，诊断日志未进入产品。另附[逐帧数据](evidence/2026-12-21-android-dash-replay/dash.txt)及[原有 47 项源码差异复核](evidence/2026-12-21-android-dash-replay/source-review.json)。
