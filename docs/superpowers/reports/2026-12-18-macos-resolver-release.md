# macOS 解析器最低系统版本与增量签名

基于 `6de4dadd`，接续[源解析器增量构建](2026-12-18-resolver-release-inputs.md)和[发布包签名检查](2026-12-18-macos-pub-signing.md)。历史脚本交接测试见 [P05 记录](2026-09-26-remaining-05-live-business.md)。

## 原生解析器的最低系统版本

使用 Flutter 3.50.0、Xcode 27.3、Apple Silicon 和 macOS 27.2。通过本地路径引用按 Pub 清单复制的九个包，使用解析器示例的 macOS 工程和内置 MP4，分别启用和禁用 SwiftPM。运行 `flutter pub get --offline` 和 `flutter build macos --release --no-pub`。

解析器和示例声明支持 macOS 12。两份应用的宿主、Flutter、播放器和 FFmpeg 的 arm64、x86_64 切片均以 12.0 为最低版本，只有 `yl_script_runtime.framework` 的两个切片标记为 13.0。构建钩子输入均指定 `macos.target_version = 13`，CBuilder 因此向 Clang 传入 `-mmacos-version-min=13`。钩子现在仅在 macOS 输入高于 12 时显式使用 12.0 编译该库。未调整 SDK 或编译后的二进制文件，iOS 和 Android 的参数保持原样。

在 `packages/yl_player_source_resolver` 运行 `flutter test --no-pub test/build_hook_test.dart`。测试指定目标版本 13，通过 `xcrun vtool -show-build` 检查生成的库。首次与两套 Release 编译并行时测试在 30 秒超时，现为这项原生编译测试预留 2 分钟。独立复测时旧代码在版本断言处失败，实际值为 13.0，修复后通过。保留了原有的包含文件依赖检查。

## 仅改动 Dart 入口后应用签名失效

两份应用首次通过严格校验。只改临时宿主的 Dart 入口后，不清理缓存再次构建。两种集成均报告构建成功，但 `codesign --verify --deep --strict -vv` 均指出 `Contents/Frameworks/App.framework` 发生变化。框架自身的签名有效。CocoaPods 宿主的 `Contents/_CodeSignature/CodeResources` 比新框架早约 68 秒，登记的两个 CDHash 都与当前运行架构的框架摘要不匹配。

三个示例工程的 Flutter 嵌入阶段都没有声明输出。现在把 `$(TARGET_BUILD_DIR)/$(FRAMEWORKS_FOLDER_PATH)/App.framework` 登记为该阶段输出，让 Xcode 在框架变化时重新签名宿主。保留原签名方式和沙盒权限，没有事后手动重签。此修复仅作用于仓库中的 macOS 示例，不会修改接入方已有的 Xcode 工程。

| 验证 | SwiftPM | CocoaPods |
| --- | --- | --- |
| 修改前只改 Dart 的增量签名 | 失败 | 失败 |
| 声明输出后重新构建 | 通过 | 通过 |
| 再次只改 Dart 的增量签名 | 通过 | 通过 |
| 宿主及全部内嵌框架最低版本 | 两架构均为 12.0 | 两架构均为 12.0 |

每次签名复测均执行 `codesign --verify --deep --strict`、`lipo -archs` 和逐架构的 `otool -l`。两份应用各检查了宿主和 7 个框架，解析器每个切片都包含 8 个 `yl_js_` 动态导出。两种集成的实际构建均以解析器示例工程为基础，播放器和投屏示例通过工程配置回归检查。另在独立空目录使用解析器示例原有 Dart 入口和六个包的本地副本完成 SwiftPM Release 构建，严格签名和全部切片检查均通过。

## 本地播放与验证边界

测试入口启动 `DemoServer`，创建媒体分发实例和播放器，执行回环服务提供的脚本，对照返回的本机 MP4 地址，同一控制器静音加载、播放并停止。最低版本修复后，两种集成都有两次 AVPlayer 首帧和至少 500 毫秒的播放进度。首次 CocoaPods 测试在第二次停止时直接断言当前状态为空闲，断言失败。Apple 现有单元测试确认，停止命令返回后、空闲事件到达前，旧会话就应失效。复测入口分别记录命令返回时的帧标记和后续空闲事件，并检查是否有迟到状态。五轮复测时发现 Mac 已锁屏，两个应用都在首轮等待首帧时超时，未进入停止时序采样。尚未确认首帧超时的具体原因，也没有证据判定此前停止断言失败的原因。未修改播放器停止逻辑。

在隔离快照执行 `sh tool/check_publication.sh --archives-only`，九个包均为零警告。两轮清单路径一致，共 978 个文件。补充签名修复后，只有解析器和投屏示例的工程文件发生变化，播放器原生示例工程不在其 Pub 清单内。解析器测试 22 项、Apple 停止时序 1 项、归档及工程检查 21 项、Apple 链接检查 6 项通过。

本轮使用本机临时签名，未在 macOS 12 或 Intel Mac 上验证实际运行。旧版 SwiftPM 应用在 macOS 27.2 上也能播放，不能由版本标记差异推断旧系统上的具体失败方式。未执行正式签名、公证、商店发布或托管 CI。
