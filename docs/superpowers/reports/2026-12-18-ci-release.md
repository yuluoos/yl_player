# 第 215 次完整 CI 失败复核

远端[第 215 次运行](https://github.com/yuluoos/yl_player/actions/runs/50074374871)检查的是 `ca39e895`。本地基于 `2df68bc2` 修复两处失败。发布汇总因依赖任务失败而拒绝放行，保留该要求。

## Apple 停止播放回调

[iOS 原生任务](https://github.com/yuluoos/yl_player/actions/runs/50074374871/job/154378087642)只有 `RunnerTests/testStopClearsRetainedAVSourceAndFencesQueuedCallbacks()` 失败。两秒内未等到定时投递的主队列标记。日志没有显示停止后的额外事件，也不能确定当时主队列阻塞的具体原因。

打开 AVPlayerItem 时，初始状态观察会把回调提交到主队列。测试现在在主执行器内连续执行打开、停用、定位、停止和尝试恢复，再向同一队列提交完成标记并异步等待，最长十秒。保留了停止后仅发布一次空闲状态、旧媒体信息清空和纹理不被注销的断言。两个独立应用的测试源与主示例同步更新。

使用 Xcode 27.3，关闭并行测试。先定向执行五次，再通过 `test-without-building` 运行完整的 `RunnerTests` 类。下表分别列出两轮结果，整类复测包含同一用例。

| 环境 | 定向重复 | 整类复测 | 跳过 |
| --- | ---: | ---: | ---: |
| iPhone 17 模拟器，iOS 27.3 arm64 | 5/5 | 11/11 | 0 |
| macOS 27.2 arm64 | 5/5 | 12/12 | 0 |

在两个示例工程的 `Runner.xcworkspace` 上，用 `xcodebuild test` 指定 `-only-testing:RunnerTests/RunnerTests/testStopClearsRetainedAVSourceAndFencesQueuedCallbacks -test-iterations 5`。通过 `xcresulttool get test-results tests` 核对每个重复节点，iOS 各轮用时 0.379、0.042、0.120、0.027、0.007 秒，macOS 各轮用时 0.024、0.003、0.004、0.007、0.004 秒。

历史测试来源和当前测试清单校验通过，iOS 911 项、macOS 968 项为清单数量。脚本回归 84 项通过，1 项因缺少本地历史运行日志跳过。

## Android 依赖解析

[API 24 任务](https://github.com/yuluoos/yl_player/actions/runs/50074374871/job/154381547956)在应用构建前解析 Flutter Gradle 插件时，访问 Maven Central 连续收到 HTTP 429。涉及 Kotlin 的 `kotlin-stdlib`、`kotlin-gradle-plugin-api` 2.2.0，以及 `kotlin-gradle-plugins-bom` 2.2.0 和 2.2.20。Flutter 间隔 100 毫秒的重试也失败。首个播放用例没有启动。

单元任务成功后保存 Gradle 模块依赖，API 24 和 36 任务只读取相同键下的缓存。缓存键包含运行器系统和架构、工作流、依赖锁、Gradle 脚本与属性文件。保留正常的在线依赖解析，缓存未命中或缺少某项依赖时仍需访问上游。

以 Gradle 9.1.0、JDK 17 和 Flutter 3.44.0 的 `packages/flutter_tools/gradle` 源码在 macOS 上构造隔离工程。分别从 `yl_player_android/example/android` 和 `yl_player/example/android` 复制原始 `settings.gradle.kts`，使用独立的 Gradle 用户目录和空应用模块，限定在远端失败的插件解析阶段。

1. 空缓存运行 `gradle --offline help`，无法解析 Kotlin DSL 插件。
2. 单元工程在线解析后，仅复制 `caches/modules-2/files-2.1` 及 `metadata-2.*`。四个受限 POM 文件均存在，复制前后逐字节一致。在独立 Flutter 插件目录执行 `gradle --offline buildEnvironment` 通过，依赖图没有未解析项。
3. 单元工程从空缓存在线运行 `gradle help` 共用时 5 分 50 秒。将上述两个目录复制到新用户目录，主示例的独立配置工程用全新的 Flutter 插件源码执行 `gradle --offline help`，58 秒通过。未复制编译输出、Gradle 锁或转换缓存。

两次配置都有 Gradle 内嵌 Kotlin 2.2.0 与 Flutter 插件请求 2.2.20 的版本警告。本轮没有调整工具链。两项任务通过同一个 [YAML 锚点](https://docs.github.com/en/actions/reference/workflows-and-actions/reusing-workflow-configurations)引用缓存参数，本地已解析工作流并比对参数。

## 发布范围

此轮验证覆盖插件解析和指定的 Apple 原生测试。未在 GitHub 上复跑完整矩阵，未重跑 Android API 24 和 36 播放，也未对原 CI 的负载条件做复现。首次下载仍可能受上游限流影响。当前源码的正式发布状态保持未通过。
