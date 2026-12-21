# 荣耀 STF-AL00 小尺寸 AVC 兼容性与音频焦点复测

2026-12-21，Android 9 / API 28，arm64。基线 `0111faca`，本轮源码清单 `7e38c12b`。使用本地媒体和回环 HTTP 服务，独立 Debug 测试包均在应用内静音。[设备、样片、对照及测试结果](evidence/2026-12-21-android-avc-focus/results.json)

## 拒播原因与处理范围

[缓冲验收](2026-12-21-android-buffer.md)曾用 320×180 对照样片完成缓冲检查，原 160×90、60 fps、带 B 帧的 AVC 文件仍不能播放。修复前用原始 MKV 复现了 `decoder.unavailable`。媒体轨道为 AVC High 1.2，Media3 未读到声明帧率，唯一候选是 `OMX.hisi.video.decoder.avc`，系统报告的最小尺寸为 128×128。Media3 给出超出能力的结果，播放器在初始化前排除了该轨道。

直接把原始参数和数据交给同一台手机的 MediaCodec，配置高度为 90 时输出 32 帧，SurfaceTexture 观测到 20 次帧回调。解码器返回高 96 的缓冲区，裁剪后高 90、宽 160。以 96、128 为配置高度的两组诊断也输出相同裁剪。仅诊断对照改动过配置高度。

[播放器](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlOutputRenderersFactory.kt)只在 Media3 报告超出能力时复核。限定 STF-AL00、API 28、明文 Matroska、160×90、逐行 8 位 AVC High 1.2，检查 SPS 和初始化数据，声明帧率不得高于 60。策略筛选后必须只有上述厂商解码器。使用 128 行的副本查询其余能力，交给解码器的视频尺寸和原始数据保持不变。未全局放开超出能力选轨、软件解码或强制硬解。

## 公开接口

| 场景 | 结果 |
| --- | --- |
| 修复前，回环 HTTP | 原片拒播，320×180 对照定位后到 8.682 秒 |
| 修复后，本地文件，硬解优先 | 原片首帧成功，严格策略请求失败后原会话定位并播放至 8.565 秒 |
| 修复后，回环 HTTP，系统默认 | 原片定位到 8 秒后进度到 8.605 秒，新增 43 帧，尺寸 160×90 |
| 同包对照 | 320×180 进度到 8.658 秒，新增 19 帧 |

两份网络样片的硬缓冲上限都在候选请求前被拒绝。三条路径的解码模式均为 `unknown`。原会话可用时再以 `hardwareRequired` 加载同一源，均得到命令级、不可重试的 `decoder.unavailable` 和非空诊断编号，消息和编号未包含原始定位符。未赋予 API 28 硬解证明能力。

## 音频与跨段回归

两个独立 UID 在系统中竞争焦点，使用测试应用自己的音频文件。短暂和长时间临时失焦、请求降音三项中，此设备暂停播放，归还焦点后自动恢复。永久失焦和用户手动暂停两项保持暂停，显式播放后恢复。宿主管理音频时播放继续。六项均通过。系统降音请求的观测只代表本机行为，没有做声学测量。

原生包 22 项通过，包括 6 项切源中的音频操作、10 项双会话解码器恢复、3 项 Media3 延迟释放、2 项受控软解帧预算和资源回收，以及 1 项 DASH 跨编码生命周期。受控软解用例使用测试准入，不能作为量产固件的 CPU 预算验收。DASH 本轮数据见[原始记录](evidence/2026-12-21-android-avc-focus/dash.txt)和[统计](evidence/2026-12-21-android-avc-focus/results.json)。五组各三轮共 1,520 对画面和音轨时间，无缺失。最大音画偏差 42.058 ms，跨段额外间隙最大 58.624 ms，均在原定 70 ms 和 100 ms 上限内。

## 复验说明

- 在示例工程以 `--dart-define=YL_ANDROID_API=28` 运行[缓冲与诊断集成用例](../../../packages/yl_player/example/integration_test/android_budget_and_diagnostics_test.dart)。本轮隔离入口只调用 `verifyLegacyAvcFile` 和两次 `verifyReorderedBufferRejection`。焦点测试使用[本地音频入口](../../../packages/yl_player/example/integration_test/android_audio_focus_peer_test.dart)和[单独的系统焦点对端](../../../tool/rtmp_acceptance/README.md#competing-audio-focus)。
- 离线 Flutter 工程调整了临时锁文件中的 7 个依赖和 4 份分析配置。测试工程使用独立包名，加载前设音量为零。首次 Flutter 自动清理尝试原示例包名时系统报告没有该包。随后统一临时 namespace 与应用 ID，确认最终两份测试包均已移除。未改变系统音量、配对或输出设置。
- JDK 17 相关 JVM 测试 143 项通过，无跳过。新增[设备、编码参数和异常数据边界检查](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlSmallAvcSupportTest.kt)。Dart 静态分析通过。
- [源码复核](evidence/2026-12-21-android-avc-focus/source-review.json)保留既有 47 项通过声明。Android 仍有 19 组未完成。小尺寸原片已通过，其他 AV1 机型和物理输出仍需复核。本次没有蓝牙耳机，前台断开、重连和手动重播仍待验证。严格硬解的正向证明和生产软解 CPU 超限恢复仍需合格设备。
