# Android Release 混淆检查与真机播放

基线为 `6752d304`。在[上轮独立应用构建记录](evidence/2026-12-17-local-release/checks.json)基础上，补查 R8 处理后的 JNI 方法。当前插件的保留规则在本轮构建中有效，未修改播放器运行时代码或混淆配置。

## 独立应用

在干净目录运行 `sh tool/check_consumers.sh --android-only`。11 项消费端脚本测试、依赖检查、Debug 和 Release 构建、最终 APK 校验均通过。使用 Flutter 3.50.0、JDK 17、Gradle 9.5.0、AGP 9.3.1、R8 9.3.16 和 Android Build Tools 36.0.0。

- 用 `dexdump -n` 检查类定义。桥接类的 25 个实例 native 方法名与 arm64-v8a、armeabi-v7a、x86_64 三份 JNI 导出清单一致。包内 JNI 库的 SHA-256 均与清单一致。
- 根据 R8 映射找到实际接收类。逐类检查文件源和网络源的 `read`、`seek`、`seekTime`，以及软解预算的 `reserveNative`、`releaseNative`。共检查 8 处方法名、签名和实例方法属性。
- 独立应用和真机测试应用的 APK 均通过 `zipalign -c -P 16 4`。

反例只在临时插件副本中清空 `android/consumer-rules.pro`，让独立应用依赖该副本，重新执行依赖解析和 `:app:assembleRelease`。构建成功，旧脚本因 DEX 中仍有桥接类描述符而放行。新脚本拒绝同一 APK 和映射文件，指出 `YlFileByteSource` 缺少符合 JNI 约定的三个回调。反例未装机。

| APK | SHA-256 |
| --- | --- |
| 独立应用，未签名 | `32352d0da529d2c1b8c6be06b65fe875b6c999e522b1a9323e3b3182f8379ac4` |
| 移除保留规则的反例 | `67ef83a9d06aef18db16f78a78cc3eaead4d50d97fcaf3e30e1568de9f3b9b83` |
| 真机测试应用，调试密钥签名的 Release 构建 | `a36dba39d482c06b74bc03381370d6eb2203a349eb89e4158551c41f6633cdef` |

## OPPO CPH2065，Android 12，API 31，arm64-v8a

另建独立 Flutter 应用，使用公开 API 和 `packages/yl_player/example/assets/test_media/format_matrix` 中的本地素材。全程静音，复用同一个 `YlPlayerController` 和 `YlPlayerView`。每轮加载 `YlFileSource`，等待首帧和进度达到 500 ms，检查呈帧状态、视频尺寸信息及音轨。暂停后定位到 2 秒，恢复播放到至少 2600 ms，再停止。表内数据为媒体时间轴位置。

| 素材 | 引擎 | 解码器 | 首次采样 ms | 定位 ms | 恢复后 ms |
| --- | --- | --- | ---: | ---: | ---: |
| mkv-avc-aac.mkv | media3 | c2.mtk.avc.decoder | 665 | 2000 | 2773 |
| avi-avc-mp3.avi | managedFallback | c2.mtk.avc.decoder | 744 | 2000 | 2682 |
| mkv-av1-opus.mkv | managedFallback | c2.android.av1-dav1d.decoder | 750 | 2000 | 2772 |
| mkv-avc-aac.mkv 再次加载 | media3 | c2.mtk.avc.decoder | 634 | 2000 | 2657 |

四轮恢复后均有呈帧，停止后均回到 idle，进度、当前帧和音轨列表清空。应用报告零失败。设备上的 APK 摘要与本机构建一致，测试结束后已卸载。

## 发布边界

设备页大小为 4 KiB。ZIP 对齐检查不能证明 16 KiB 设备上实际播放通过。本轮未人工评价画质或声音，未验证网络播放、正式签名或其他 ABI 的真机行为。

本机 Flutter 3.50.0 要求 Gradle 至少为 9.3.1，搭配仓库示例的 9.1.0 时在构建前被拒绝。独立应用使用本机 Flutter 模板生成的工具链，保留版本检查。未复跑固定 Flutter 3.44.0 的 CI 矩阵，未变更正式发布验收结论。
