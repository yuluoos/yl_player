# Pixel 6 Pro 刷新率切换时的 HDR 字幕换句

2026-12-30 · Android 16 · arm64 Release · 本地明文 PQ HEVC 25 fps · 静态 SRT

本次只在手机上跑了一次刷新率切换窗口。沿用[上轮](2026-12-30-android-pixel-refresh.md)的 7 个换句点，直接读取旧版 ceiling 存档作为对照。未重跑完整的 75 次换句或其他已通过场景。全程静音，测试后卸载临时包。

## 观察与修复

屏幕从约 120 Hz 切到 60 Hz 时，视频的目标送显时间仍短暂按约 8.33 ms 的间隔排列。旧版只根据视频帧节奏计算位置采样时间，沿用了 120 Hz 时的合成余量。第 44 帧的位置通知已在视频目标送显前约 43.1 ms 发出，窗口准备好时却仅剩 4.39 ms，实际呈现比视频晚 16.65 ms。

在原有 Pixel 本地 HDR 连续换句路径中，播放器现在会在决定采样时间时读取默认屏幕刷新率。仅当最近的 25 fps 送显记录仍指向快速刷新且屏幕已报告 58 至 62 Hz，才多预留一个约 8.33 ms 的刷新周期。屏幕读数缺失、仍处于 120 Hz，或视频节奏已经稳定在 60 Hz 时沿用原先的调度。没有修改字幕时间、播放进度或系统刷新率。

## 定向实测

| 记录 | 提前 | 同次刷新 | 迟显 | 第 44 帧窗口准备余量 |
| --- | ---: | ---: | ---: | ---: |
| 旧版 ceiling，678db3cd | 0 | 6 | 1 | 4.39 ms |
| 本轮 shift | 0 | 7 | 0 | 22.03 ms |

- 第 38 帧采样时屏幕报告约 120 Hz，第 44 和 50 帧报告 60 Hz。两次定时均为字幕合成预留了约 52 ms。第 44 帧位置通知在目标前约 50.6 ms 发出，窗口与视频同次呈现。
- 第 26、32、38、44、50、56、62 帧均有唯一的应用窗口记录和对应的视频帧。Flutter 事件中每次换句的文本长度按预期交替，各自能匹配独立的位置更新。同轮额外采到的第 68 帧也同步，未计入上表。
- 窗口呈现时间减去视频层呈现时间就是换句偏差。准备余量按 Media3 的送显目标减去窗口就绪时间计算。记录可判断是否错过刷新，无法直接判断旧字幕像素是否完全消失。单次测量也不能给出延迟上限。
- 新增 Kotlin 单测 `reservesOneExtraFastSlotOnlyWhileTheWindowHasSlowedDown` 通过。使用旧版第 44 帧之前的五个送显时间，按距目标 60 ms 重放。两种刷新率下的等待分别为 8 ms 和 16 ms，并覆盖读数缺失及节奏稳定后的回退。

## 复核与范围

运行 [verify.py](evidence/2026-12-30-android-pixel-cadence/verify.py) 可校验两组摘要、送显配对、新版换句事件和定时余量。[清单](evidence/2026-12-30-android-pixel-cadence/receipt.json) 记录相关源码、样片、测试包及观测文件摘要。沿用上轮 [Flutter 入口](evidence/2026-12-30-android-pixel-refresh/Refresh.dart.template) 和 [图层采集](evidence/2026-12-30-android-pixel-refresh/layers.py)，本次轮询 10 次。隔离包应用了[短测改动](evidence/2026-12-30-android-pixel-cadence/short.diff)、[位置和刷新率日志](evidence/2026-12-30-android-pixel-cadence/measure.diff)以及[视频送显日志](evidence/2026-12-30-android-pixel-firstedge/release.diff)。swaps 每行依次记录字幕起点、采样时媒体位置、屏幕刷新率、计划等待毫秒数和单调时间戳。

严格发布检查仍有 6 项 Android 外部证据缺失，另有 27 项源码变化待复核。此次明文内屏测试没有覆盖受保护 HDR 合成、物理同步或外接显示，CAP-SUB 与 REG-VIEW 仍保持未完成。
