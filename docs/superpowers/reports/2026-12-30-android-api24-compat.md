# Android 7.0 接口兼容性与 Release Lint

2026-12-30，基于 `46eb10ad`。Android 库 Release AAR 构建成功，清单仍为 minSdk 24。**REG-OS 仍缺有合格 AVC 解码器的 API 24 真机和九项正向视频用例。** 本轮没有重复之前通过的纯音频播放和严格硬解拒绝用例。

## 发布构建

在 `packages/yl_player/example/android` 执行 `./gradlew --offline :yl_player_android:lintRelease :yl_player_android:assembleRelease`。[分步结果及文件摘要](evidence/2026-12-30-android-api24-compat/receipt.json)记录了以下变化。

| 检查范围 | 错误 | 警告 |
| --- | ---: | ---: |
| 旧版，仅 NewApi 和 InlinedApi | 23 | 3 |
| 调整版本判断和颜色字段读取后，完整 Release Lint | 789 | 7 |
| 显式声明 Media3 接口使用后，完整 Release Lint | 6 | 7 |
| 限定下述单个方法例外后，完整 Release Lint | 0 | 7 |

最初的 23 项包含 Lint 未识别的版本判断，不能据此认定有 23 处真机崩溃。音频焦点、广播接收器、解码器和 Widevine 的版本判断沿用生产环境的 SDK 值，统一声明版本检查语义。音频焦点请求的创建和提交放入同一 API 26 分支。设备预配入口保留 API 28 下限，内部方法标出调用前提。原生颜色检查改为先确认键存在，再用单参数读取，缺项或不匹配时拒绝转换。该 AV1 播放路径仍只对原有 API 31 配置开放。

显式选择使用 Media3 不稳定接口。小米电视 DASH 转场还使用 [Media3 1.11.0 的 protected 扩展方法](https://github.com/androidx/media/blob/1.11.0/libraries/exoplayer/src/main/java/androidx/media3/exoplayer/video/MediaCodecVideoRenderer.java#L995-L1004)，但[返回类型限制在库组内](https://github.com/androidx/media/blob/1.11.0/libraries/exoplayer/src/main/java/androidx/media3/exoplayer/video/PlaybackVideoGraphWrapper.java#L69-L74)。仅对 [createPlaybackVideoGraphWrapper](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlDashTransitionRenderer.kt) 局部抑制 RestrictedApi 的六处报告，保留转场首帧等待逻辑。未关闭全局检查或添加 Lint 基线。内部接口依赖依然存在，升级 Media3 时须复核签名及电视跨段表现。其余七项警告为两项版本更新提示和五项 toUri 写法建议。

## 新增的运行时验证

[原生测试](../../../packages/yl_player_android/android/src/androidTest/kotlin/dev/ylplayer/yl_player_android/YlAndroidApiBoundaryInstrumentedTest.kt)使用独立 debugAndroidTest 包。两台设备均已卸载临时包。没有申请 DRM 许可、设备预配、请求音频焦点或修改系统设置。

- Android 7.0 arm64 模拟器 5/5 通过。逐个移除和替换颜色字段，检查旧系统的 Widevine 拒绝和预配入口、解码器证据、接收器注册及注销。通过空流和视频效果启用、停用、重置并释放 DASH 渲染器，核对 Media3 版本。不解码视频、不验证电视画面或转场时序。使用 Google APIs 修订 29 的镜像，按 SDK 清单校验下载包，结束后关闭并清理隔离镜像。
- Pixel 6 Pro，Android 16 / API 36，仅跑新版分支 2/2。核对解码器硬件与软件标志、原生探测与播放器清单一致，以及带接收器导出标志的注册和注销。

## 历史记录与剩余门槛

原 REG-AUDIO 回执直接引用会变化的 YlRtmpPcmClock.kt。新增文件注解后，该引用与历史 SHA-256 不再相符。保留[原回执](evidence/2026-12-30-android-pixel-securepq/acceptance/android-reg-audio.json)，在[新副本](evidence/2026-12-30-android-api24-compat/android-reg-audio.json)中仅把该引用改为[当时源码的逐字节副本](evidence/2026-12-30-android-api24-compat/38babaf8-YlRtmpPcmClock.kt.txt)。原始文件哈希、候选源码哈希、检查项和结果均不变。

台账结构校验退出 0，严格发布校验退出 1。历史候选 `38babaf8` 的 Android 结果为 29/33。新源码尚未统一复核，四组外部缺项仍为 REG-OS、CAP-DRM、CAP-DV-MAP、CAP-DV-OUT。
