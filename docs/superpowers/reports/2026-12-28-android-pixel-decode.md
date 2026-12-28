# Android 解码策略、Pixel 6 Pro 真机验证与软解准入复核

2026-12-28。Pixel 6 Pro，Android 16 / API 36，arm64，固件 CP1A.260405.005 / 15001963。[预先记录的 H.264 判据](evidence/2026-12-28-android-pixel-decode/gate.json)与[构建清单](evidence/2026-12-28-android-pixel-decode/builds.json)包含完整固件、样片、探针、APK、DEX、Dart AOT 和 JNI 库摘要。本轮只在 Pixel 上加测新场景和失败对照。所有输入均为自有本地文件，应用管理音频焦点，音量设为零。全程保持 USB 连接，没有更改系统设置或覆盖温控读数。

**发布结论**　Android CAP-DECODE 对现有生产准入范围通过。三种策略、实际硬解证据、双路径失败、未获准机型拒绝、受控硬解回退、超限保护和重建均有记录。[整组声明](evidence/2026-12-28-android-pixel-decode/android-cap-decode.json)保留历史输入及本轮测量。Pixel 实验配置未通过持续播放判据，继续排除在产品支持范围之外，未作为生产软解通过项。Android 仍有 10 组未通过。

## 正式版本的判断范围

[REQ-11 与 CAP-DECODE](../specs/2026-09-20-playback-expansion-requirements.md)要求区分解码策略，证明实际硬解，按设备与输入限制软解，在资源超限时安全失败，并保留独立画质约束。复核基于提交 `43e7b53d` 对应的统一源码 `9bc29e36`。没有修改产品代码、生产准入表、重试策略或发布检查器。

- 正式软解仍限[已列出的 OPPO 机型、系统和精确配置](../../../packages/yl_player_android/README.md)。[准入表](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlSoftwareDecodeAdmission.kt)限定 H.264 的库摘要、线程、像素格式、尺寸和帧率。[系统 AV1](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlPlatformAv1.kt)另核验系统组件、软件属性、序列头、位深和色彩。HEVC 未获软解准入。
- Pixel 的正式路径有硬解时验证实际输出，缺少合格解码器时明确拒绝。另在独立测试包中评估受控的 Pixel 软解候选。候选资格单列，不能用它替代正式软解的实测证据。
- [旧系统的未知解码器](2026-12-21-android-avc-focus.md)没有获得强制硬解资格。[解码器及内存保护](2026-12-22-android-memory-decoder.md)验证强制硬解失败不破坏原会话，受控 CPU 超限能终止并重建。[小米电视的输出重建](2026-12-26-android-mitv-software-preview.md)与[手机末帧定位](2026-12-28-android-oppo-refill-tail.md)保留各自的注入条件。沿用[档位及画质约束](2026-12-28-android-abr-unified.md)对固定档、跨段身份、独立上限及动态范围的验证。未复测已通过的播放场景。

## Pixel 的 H.264 路径

MPEG-PS，320×180、24 fps、Constrained Baseline、8 位 4:2:0 和 MP3。三种策略按原 Media3 入口与生产回退链执行。受控故障通过临时 [Kotlin 工厂](evidence/2026-12-28-android-pixel-decode/PixelProbe.kt.template)注入，未添加产品开关。

| 输入条件 | 观察 |
|---|---|
| 系统默认、硬解优先、强制硬解 | 三次均报告硬件模式和 `c2.exynos.h264.decoder`。红绿蓝白四个画面正确，选中音轨，全部自然结束。 |
| 强制硬解，模拟找不到解码器 | 两次查找均为空，返回命令级 `decoder.unavailable`。 |
| 强制硬解，模拟初始化失败 | 两次均尝试不存在的组件，返回命令级 `decoder.unavailable`。 |
| 硬解优先，生产准入表，模拟无硬解 | 未放行 Pixel 软解，返回命令级 `decoder.unavailable`。 |
| 硬解优先，测试准入，模拟初始化失败 | 实际报告 `ffmpeg-h264` 软件模式，四个颜色标记通过，正常结束。 |
| 系统热状态为 1，测试准入 | 首次资源观测为非正常，返回命令级 `resource.exhausted`。 |
| 系统热状态为 0，测试单包上限缩为 1 字节 | 开始解码后返回会话级 `resource.exhausted`。 |

五次拒绝都带有非空诊断编号且不可重试。首版工厂仅模拟第一次硬解不可用，另一次正常的硬件尝试仍能成功，三条预期拒绝的场景因此失败。修正版只补测这三条，在主、备两次尝试中施加相同故障，并记录第二次调用。初次结果保留，不计作拒绝成功。

## Pixel 受控候选

临时配置只匹配本次固件、JNI 摘要和上述 H.264 一档。双线程，32 MiB 自有内存、64 帧、1 MiB 单包、单次解码最多 1 秒，1 秒窗口最多 600 毫秒进程 CPU。使用实际进程时间、温控回调和共享预算。持续测量等待系统自然回到热状态 0 后才启动。

**候选未通过。** 600.101 秒内从片尾回跳到 200 毫秒并重播 126 次，少于预定的 140 次。每次循环包括播放到自然结束、检查终态、定位和重启，不能把回跳数直接换算成解码帧率。首次四种颜色均匹配，此后每个完整循环复核绿、蓝、白。380 次取色都在每通道 24 的容差内。120 个播放采样的热状态均为 0，平均应用 CPU 为单核的 44.02%，采样峰值 PSS 为 235,877 KiB。没有出现资源错误。这些结果不足以证明回跳偏慢的具体原因。

手机日志滚动后，使用前段保存的 418 条记录和结束时的 393 条记录。两者有唯一的 305 条连续完全相同的交集，按原顺序合并为 506 条。复核脚本检查前后两段摘要、交集、各轮标记、采样间隔以及末次回跳计数。

应用 CPU 按单核 100% 计算，取首次播放采样和结束读数之差。PSS 包含 Flutter、音频和图形等整个进程，不能与软解自有内存上限直接比较。取色来自 PixelCopy 合成表面，不能证明物理光学同步或扬声器输出。

## Pixel 强制 AV1 硬解

使用正式插件，构建副本中的 Android、lib 和 pubspec 共 160 个发布范围文件均与统一源码逐项匹配。[独立入口](evidence/2026-12-28-android-pixel-decode/av1.dart)强制硬解 720p24，四次取色后在播放中切换到 1080p30，确认会话不同。新会话取色四次后定位至 6.1 秒，再读取六次颜色直至自然结束。两段均持续报告硬解模式和 `c2.google.av1.decoder`，合计 14 个标记匹配，音轨保持选中。所有临时包已卸载。

首轮误用了 H.264 的纯色参考，绿色实测 `00D700` 超出了相对 `00FF00` 的容差。[独立参考计算](evidence/2026-12-28-android-pixel-decode/reference.py)用 FFmpeg 对两条实际输入各取 12 帧中心像素，均为 `FF1800 / 00D700 / 000FFF / FFFFFF` 循环。[初版](evidence/2026-12-28-android-pixel-decode/av1-initial-gate.json)与[修订判据](evidence/2026-12-28-android-pixel-decode/av1-gate.json)仅参考颜色不同，每通道容差仍为 24。两包 DEX 和底层库摘要一致，只有 Dart 测试逻辑变化。

## OPPO 正式软解记录

[按规格复核](evidence/2026-12-28-android-pixel-decode/profiles.json)覆盖 OPPO CPH2065 固件 Q.202206292303 的 H.264 一档、AV1 十七种输入组合。按帧率和色彩分别计数。十七组有 600 秒测量，最初的 320×180 AV1 仅引用[短片与错误对照](2026-12-15-android-cph2065.md)，不据此宣称该档通过十分钟长播。

- [H.264 与两档 24 fps 高清 AV1](2026-12-15-android-decoder-profiles.md)各有 120 次热状态采样。H.264 走 FFmpeg，AV1 为系统 dav1d，分别执行 1 秒内 600 毫秒、5 秒内 3000 毫秒的应用 CPU 上限。系统媒体进程单独计量。
- [1080p 资源控制](2026-12-24-android-av1-network-cpu.md)和[连续拼接复测](2026-12-24-android-av1-joins.md)保留失败对照。最终 720p 与 1080p 各 18,000 帧的提交时间戳与输入一致，最高热状态为 0。其余帧率、标清矩阵及色彩参考见逐档记录。
- 本次复核不扩大软件支持范围，也不替代 CAP-FORMAT、REG-VIEW、REG-OS、性能基线或受保护输出验证。

## 离线核对

[汇总结果](evidence/2026-12-28-android-pixel-decode/results.json)由[分次观测](evidence/2026-12-28-android-pixel-decode/observations.json)生成。以下命令不连接手机或重新播放。

```sh
cd docs/superpowers/reports/evidence/2026-12-28-android-pixel-decode
python3 -B verify.py
python3 -B profiles.py
```

输入文件保存在本机时，可运行 `python3 -B reference.py <format_matrix 目录>` 比较原文件摘要与 FFmpeg 取色。使用 [prepare.py](../../../tool/decoder_probe/android_budget/prepare.py) 的 `--profiles` 准备独立宿主。H.264 包以本目录的 `pixel.dart` 为入口，复制 `PixelProbe.kt.template` 到插件副本的 `YlBudgetProbe.kt`。AV1 包以 `av1.dart` 为入口，恢复原始插件注册并移除测试工厂。两个入口共享原测试宿主的 PixelCopy 和资源观测通道。每个用例独立冷启动，按照 `profile` 参数命名。只保留对应进程的测试记录，未收集其他应用日志。

[发布台账](../../../tool/release_readiness/inventory.json)沿用原冻结清单。上一轮统一源码逐行迁移的校验脚本针对提交 `43e7b53d` 当时的 55 项台账，历史文件及其摘要保持不变。当前台账使用 `python3 -B tool/release_readiness/check.py --require-ready` 校验，其他发布缺口仍然阻塞发布。
