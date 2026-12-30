# Android 杜比视界在原生画面换屏后重新检查输出

2026-12-30，基于 `08b35402`。**修复了只在解码器选择时检查默认屏幕、原生画面换屏后仍沿用该结论的问题。CAP-DV-OUT 仍需真实链路验收。**

## 复现与行为

旧版将解码器输入设为 Profile 8 后，即使无法确认新 Surface 所在屏幕，`switchNativeOutput` 也会成功返回。[本次回执](evidence/2026-12-30-android-dolby-display/receipt.json)记录了原失败断言、修复后定向用例和构建摘要。

- 普通和受保护的 SurfaceView 在主线程获取视图所在的显示器编号，交给播放器工作线程。已有的安全输出标志、密钥状态和解码器限制仍然独立生效。仅有安全标志无法证明支持杜比视界。
- [显示能力检查](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlDolbyDisplay.kt)在 API 34 起读取[当前模式的 HDR 类型](https://developer.android.com/reference/android/view/Display.Mode#getSupportedHdrTypes())，较早版本读取[显示器的 HDR 类型](https://developer.android.com/reference/android/view/Display.HdrCapabilities#getSupportedHdrTypes())。目标不明确、失效或缺少 Dolby Vision 时，拒绝挂载并返回 `decoder.dolby_vision_unsupported`。
- 在公开输出选中杜比视界时监听显示变更，先订阅再查询。当前屏幕移除或模式不再支持时暂停并上报会话失败，沿既有失败路径释放引擎。换屏、停用或释放后旧监听器失效。受保护视图在两个安全显示器之间移动时先分离旧输出，再等待新一代画面的首帧。
- [Media3 1.11.0 的解码器查询](https://github.com/androidx/media/blob/1.11.0/libraries/exoplayer/src/main/java/androidx/media3/exoplayer/video/MediaCodecVideoRenderer.java#L859-L891)和本项目初始解码器筛选仍以默认显示器为前提。没有开放默认屏不支持但外屏支持时的起播，也没有把 Flutter 纹理当作已验证的外接原生输出。未调整 Profile 7 拒绝策略。

## 本轮新增验证

| 验证 | 结果 |
| --- | --- |
| [播放核心及显示器监听](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlDolbyDisplayTest.kt) | 5/5。未知屏幕、模式与全局能力不一致、受保护副屏不兼容、播放中失去支持、同编号屏幕旧回调 |
| [安全显示器交接](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlProtectedDisplayTest.kt) | 仅新增方法 1/1。同屏通知不重复挂载，跨屏旧帧不能揭开新画面 |
| [Pixel 6 Pro 原生测试](../../../packages/yl_player_android/android/src/androidTest/kotlin/dev/ylplayer/yl_player_android/YlDolbyDisplayInstrumentedTest.kt) | Android 16，1/1。创建应用私有的 640×360 独立副屏，真实 Presentation 中的原生视图将副屏编号交给测试端口。端口调用正式显示检查，确认拒绝不支持的目标。未镜像、读取像素或播放视频。已释放副屏并卸载测试包 |
| Android 库 | Release AAR 构建成功，minSdk 24。完整 Release Lint 0 个错误、7 个警告 |

屏幕具有杜比能力、撤销能力和受保护画面交接均由 JVM 注入。真机仅证明副屏识别和拒绝路径，未验证真实解码、外接协商、电视信号或画质。未重跑既有播放用例。

## 发布状态

台账结构校验通过，严格发布检查退出 1。历史候选 `38babaf8` 的 Android 29/33 未迁移到新源码。仍缺 CAP-DV-OUT 真实链路、CAP-DV-MAP 独立目标参考和容差、CAP-DRM 外接输出保护，以及 REG-OS 的 API 24 硬解真机。
