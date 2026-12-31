# Android 发布候选源码复核与增量回归

2026-12-31，代码版本 `e7b9c6fc`。按发布台账的文件范围，当前候选为 `8c26a68f`，共 668 个文件。**29 组历史通过记录完成影响复核，4 组仍缺外部条件。** 本轮没有连接设备，没有新增真机通过声明。跨平台总台账仍绑定 `38babaf8`，严格发布检查仍失败。

## 如何复核

[源码差异及逐组结论](evidence/2026-12-31-android-candidate/source-review.json)固定台账、候选源码、五份增量回执和每组历史记录编号。[定向回归清单](evidence/2026-12-31-android-candidate/regression.json)记录 56 条 JVM、4 条 Flutter 用例、测试源码与 AAR 的 SHA-256。新增 JVM 测试位于发布源码范围外，另按测试文件校验。

1. 使用原台账检查器重算需求、历史验收和证据文件摘要。保留历史通过记录与原始真机版本的关联。
2. 从原候选逐次应用 [DRM 错误分类](2026-12-30-android-drm-restriction.md)、[API 24 兼容性](2026-12-30-android-api24-compat.md)、[杜比显示器切换](2026-12-30-android-dolby-display.md)、[受保护挂载](2026-12-30-android-protected-ack.md)和 [DASH 杜比选档](2026-12-30-android-dash-dolby.md)的源码摘要。还原结果与当前 Android 插件逐文件匹配，共 34 个 Kotlin 正式文件、1 个 Dart 文件、5 个 Android 仪器测试文件发生变化。
3. 其余 33 项差异包括 Apple 插件 18 项、媒体核心 15 项。后者限于 Darwin 桥接、Apple 构建或测试工具和声明文件。没有变化的 Android 依赖、网络调度、直播计时、RTMP 长播和脚本执行沿用原记录。未复核 Apple 平台的功能结论。
4. 对比完整源码摘要，校验测试文件、用例去重及发布产物。Android 复核工具的退出码 0 仅表示候选和记录匹配。它不会更改三端统一源码校验或发放发布许可。

## 回归结果

- Release AAR 组装成功，Gradle 复用有效的构建缓存。产物与上次 DASH 修复后 AAR 的 SHA-256 一致。核对最低 API 24、三项关键策略类和未包含仪器测试类。Release Lint 为 0 个错误，7 个警告，其中 GradleDependency 2 个、UseKtx 5 个。
- 工程没有 testReleaseUnitTest 任务，按项目脚本使用 testDebugUnitTest。默认 Java 21 下 7 条通过，另外 50 条在 Mockito 初始化时因 Byte Buddy 1.12.22 不支持 Java 21 被阻断。切到 CI 同版 Java 17 后只补跑 47 条相关用例，全部通过。其余 3 条电视码率用例由宽泛的 DASH 名称过滤误选，排除且未计入通过。没有启用实验兼容参数。
- 另增 2 条 JVM 回归。在[普通画面绑定](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlNativeViewBindingTest.kt)中，同一 Surface 换屏后旧屏挂载失败不能覆盖新屏。在[受保护输出](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlProtectedDisplayTest.kt)中，首个挂载完成前换屏，旧帧和迟到回调不能揭开新屏，挂载响应与首帧必须来自新一代。两条均通过。
- Flutter 仅执行 protected revision ordering 四条，全部通过。没有重放无关媒体。当前没有新的物理显示、真实 HDCP 或光学测量。

## 仍缺的四组证据

| 组 | 必要条件 |
| --- | --- |
| REG-OS | 合格的 Android 7.0 API 24 AVC 硬解设备，执行 physical 分组的 9 条正向用例 |
| CAP-DRM | 合规外接 HDCP 链路和授权内容，核对真实受保护播放 |
| CAP-DV-MAP | 同源独立参考帧、目标配置及冻结容差，实际重建和映射比较 |
| CAP-DV-OUT | 支持 Dolby Vision 的真实解码器与显示链路，记录信号、模式和画质 |

## 本地核验

从项目根目录执行。首条命令校验本轮已生成的 AAR。其他机器仅复核归档证据时可省略 --aar 及路径。

```sh
python3 -B tool/release_readiness/android_candidate.py \
  --aar packages/yl_player/example/build/yl_player_android/outputs/aar/yl_player_android-release.aar
python3 -B -m unittest tool.release_readiness.test_android_candidate
python3 -B tool/release_readiness/check.py --require-ready
```
