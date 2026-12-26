# 小米电视 FFmpeg 软解暂停定位与视频输出重建

2026-12-26，MiTV-MTTP0，Android 9 / API 28，armeabi-v7a，Android 基线 `58890846`。[六次执行的日志摘录、逐帧时间与构建摘要](evidence/2026-12-26-android-mitv-software-preview/results.json)。

[上次多格式定位](2026-12-25-android-mitv-format.md)覆盖了 Media3 和原生 MediaCodec，留下纯 FFmpeg 视频软解路径。本次修复这条路径的两个问题，新增三条[原生回归测试](../../../packages/yl_player_android/android/src/androidTest/kotlin/dev/ylplayer/yl_player_android/YlFormatDecodeInstrumentedTest.kt)。未重跑已通过的硬解、平台 AV1 和弱网场景。

## 故障和改动

1. 暂停定位后，旧版进度变成 2251 ms，状态为暂停，等待两秒没有任何视频帧。[原生引擎](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlNativeFallbackEngine.kt)之前只在有平台解码器时安排预览。现在已配置的 FFmpeg 软解也使用原有工作线程、队列和 1.5 秒轮询期限。[FFmpeg 桥](../../../packages/yl_player_android/android/src/main/cpp/yl_player_ffmpeg.cpp)已过滤目标时间之前的预滚帧，暂停时直接显示第一张合格画面，随后停止预览。文件结尾先取出延迟帧，恢复播放时继续消费队列，避免重复排空。交接输出时取消待处理的预览。
2. 暂停在最后一个关键帧之后，重建输出会重新创建 FFmpeg 解码器。直接从当前解封装位置继续时，后续帧缺少参考画面，实测报 `DECODER_UNSUPPORTED`。可定位点播现在重新定位并重置输出时间线。暂停时重新交付一帧，播放时跟随当前进度恢复。无法回看的输入等待下一关键帧，这一路径未在本轮实测。

## 电视验证

| 批次 | 唯一执行的场景 | 结果 |
|---|---|---|
| baseline | 旧版暂停定位 | 2251 ms 无画面，未收到解码错误。 |
| preview | 首版暂停定位 | 测试进程因 ImageReader 要求 RGBX 8888 而电视输出格式为 0x2b 崩溃，保留为采样失败。 |
| pixel | 首版暂停定位，改为在播放器 Surface 上用 PixelCopy 取色 | 2251、1251、3900 ms 分别显示蓝、绿、白，保持暂停。每次只交付一帧，实际帧时间比目标晚 22.022、22.022、39.689 ms。恢复后从 3939.689 前进到 3981.356 ms 并正常结束。 |
| rebuild | 首版在暂停时重建输出 | 3570 ms 已显示白色，重建后恢复播放报错，未交付新帧。 |
| fixed | 修复后仅复测暂停重建，增加重建后取色 | 重建前后均为白色，帧时间均为 3606.356 ms。重建后含预览共 10 帧，时间严格递增至 3981.356 ms，正常结束。 |
| active | 播放中重建输出 | 重建时定位到 3430.636 ms，首帧时间为 3439.689 ms。共交付 14 帧至 3981.356 ms，正常结束。 |

所有时间均为媒体时间。重建由播放器配置变化回调触发，未更改电视系统设置。三个通过场次均验证释放后软解预算池占用为零。两次通过使用了含重建修复的同一份生产源码，第一次通过来自修复暂停定位后的中间版本。已验证 Android Release AAR 可以打包，电视使用单独的 Android Debug 仪器测试包。

## 验收范围

- 使用仓库自有的 320×180、24 fps MPEG-PS AVC/MP3 四色样片。测试注入无硬解条件和仅限该素材的受控软解预算，核对实际解码器为 `ffmpeg-h264`。应用静音，保持原有准入表、硬解要求和资源上限。该测试不能证明本机正式版允许软解，也不建立性能或温控结论。
- 现有原生测试包保留。六次执行均使用独立包 `dev.ylplayer.acceptance.swpreview`，安装前和卸载后均核对不存在。仅按方法运行 `YlFormatDecodeInstrumentedTest` 中新增的三条用例，失败后仅复测尚未通过的场景。
- CAP-DECODE、CAP-FORMAT、REG-VIEW 仍需其他固件与软解设备、物理音画输出、受保护 HDR 字幕与外接显示验收。Android 仍有 12 组缺首次完整验收。

保留[前序 AV1 证据](2026-12-24-android-av1-joins.md)的 SHA-256 `58ece09a512d6017c386c5fbd93e76bb0b003475ad3afe96900eed80b2aad2fa` 和[前序 HLS 续播证据](2026-12-26-android-mitv-hls-resume.md)的 SHA-256 `442cdc0f48a4f73ba58bbb90e893b90930dae8be81a790c847b1c12226d9b962`。本轮 results.json 的 SHA-256 为 `cc8252604898c609cb111ef9eef3497b14a55ba9d12e47fd2c45f71f050b01d7`。
