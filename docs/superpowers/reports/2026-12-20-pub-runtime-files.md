# 发布包运行时文件和原生 CI 选择复核

2026-12-20 基于 `8f0411b1`。本轮仅修改发布和 CI 检查及其测试，产品源码指纹保持 `84ab7a0c`。
原 45 行验收保持有效。RELEASE-CI 和 RELEASE-CONSUMERS 新增本地证据，仍需托管 CI、正式宿主及签名分发验证。

## 缺文件仍获零警告

在隔离的 Git 副本中运行 `sh tool/check_publication.sh --archives-only`。用 Flutter 3.50.0、
Dart 3.14.0 在 macOS 27.2 arm64 预检，使用临时依赖锁。未上传包。正常的 9 份清单共 992 个文件，
修复前后文件集一致，均为零警告。新版逐包核对共 512 个必需路径。

再逐个包修改临时副本的 `.pubignore`，每次只减少下表一条路径，执行 `dart pub publish --dry-run`。
9 次均报告零警告。旧校验器只拒绝最后一项，新校验器全部拒绝。正式源码没有这些缺失。

| 包 | 临时排除文件 |
| --- | --- |
| yl_player | text_subtitle_runtime.dart |
| yl_player_platform_interface | failure.dart |
| yl_player_android | YlSegmentClockAccess.java |
| yl_player_apple | Package.swift |
| yl_player_media_core | YlRtmpProtocol.swift |
| yl_player_media_delivery | YlMediaDeliveryEngine.swift |
| yl_player_cast | YlPlayerCastPlugin.kt |
| yl_player_cast_player_adapter | yl_player_cast_player_adapter.dart |
| yl_player_source_resolver | native_runtime.dart |

旧版有五个包只要求 LICENSE 和 pubspec.yaml。现在按 Git 跟踪的 Dart 库、Android 主源码、
Apple 插件源码和许可文件对照实际清单。另对包入口、原生插件注册、构建定义和原有二进制等
关键路径做独立检查。同名文件出现在其他目录不能替代必需路径。

## 依赖和 CI

- 发布脚本核对 13 条包间直接依赖，补齐 Apple 播放、媒体交付和投屏适配器的 5 条依赖约束。
  逐个模拟旧版本或移入开发依赖的 6 个场景，修复前均漏检，现在均在打包前拦截。
- 仅修改 `packages/yl_player/pubspec.yaml` 时，本地快速检查和托管工作流均漏选原生任务。
  使用临时 Git 历史执行工作流里的选择脚本及本地快速检查。现在两者都选择 Android 和 Apple，
  纯文档变化仍跳过原生任务。没有触发远程任务。
- 48 项发布、CI、公共接口及台账测试，36 项消费端测试，6 项 Apple 链接检查测试通过。
  Apple 链接检查为工具测试，未构建本轮 iOS 或 macOS 原生应用。

## 脱离工作区验证

从正常预检清单逐文件复制包内容，核对原工作区、临时检出和重建副本的内容摘要一致。
[验证记录](evidence/2026-12-20-pub-runtime-files/checks.json)列出实际排除路径、工具与制品摘要。
内容指纹为按相对路径排序的路径与文件 SHA-256 映射，按紧凑 ASCII JSON 序列化后再取 SHA-256。

- 独立 Flutter 工程以本地路径覆盖九个包，离线解析后对入口执行静态分析，并运行
  `flutter build bundle --debug --no-pub --target-platform=android-arm64`。入口引用 8 个包的类型，
  同时导出仅含库声明的 media_core，分析和内核编译均通过。
- 在重建副本执行 `sh tool/check_consumers.sh --android-only`。独立应用引用 Android 插件、解析器及
  平台接口。JDK 17、compileSdk 36、minSdk 24，Debug APK、未签名 Release APK 和 AAB 构建成功。
  检查了 R8 映射、25 个 JNI 方法与回调、三种 ABI 的解析器绑定和 12 个原生库的 16 KiB 对齐。
  bundletool 1.18.3 产出的 12 个分包均通过验证。Gradle 和 Kotlin 仍有弃用等编译提示。
  没有安装、播放、使用正式签名或上传。
- 重建使用发布预检列出的文件和本地源文件的内容。未从 pub.dev 拉取已发布版本，
  未复验 CI 固定的 Flutter 3.44.0。保留此前的[发布包对照](2026-12-17-pub-archives.md)、
  [原始回执](evidence/2026-12-17-pub-archives/checks.json)和[解析器交付复核](2026-12-18-resolver-release-inputs.md)。
