# iOS 独立应用的真机 Release 构建

基于 `52e7a59e`，使用本机 Flutter 3.50.0、Xcode 27.3 和 CocoaPods 1.17.0。此前的[持续集成检查](2026-11-11-ci-gates.md)和[macOS 发布包验证](2026-12-18-macos-pub-signing.md)覆盖了 iOS 模拟器。原有 iOS 链接检查固定读取 `Debug-iphonesimulator`，没有构建或检查真机切片。

## 两组宿主

- 按九包 Pub 预检清单还原播放器、平台接口、Android、Apple 和媒体核心的发布文件。在两个独立 Flutter 应用中使用发布示例，分别启用和关闭 SwiftPM，设置 iOS 15.0，执行 `flutter build ios --release --no-codesign --no-pub`。两个真机目标均构建成功。Flutter 报告 SwiftPM 应用 24.6 MB，CocoaPods 应用 26.8 MB。
- 在仓库原有的 Apple 消费者工程中分别执行下列命令。每条命令均构建模拟器 Debug 和通用 iOS 设备 Release，四份应用均通过最终检查。两个配置各自保留构建结果，单元测试入口继续跑 Debug。

```sh
sh tool/check_apple_consumer.sh --platform ios --manager swiftpm --link
sh tool/check_apple_consumer.sh --platform ios --manager cocoapods --link
```

四份 Release 应用都只含 arm64 真机版本的宿主和框架。宿主、播放器插件、FFmpeg 桥接库的最低系统版本均为 15.0。内嵌桥接库和仓库 `ios-arm64` 切片的 SHA-256 均为 `2d81e4f3b3c26233c870340523a49078d75372c523892ff4b04a242b7c193736`。

## 反向验证

在独立 Release 副本里仅把 `App.framework/App` 替换为 arm64 模拟器版本。两者架构和最低系统版本相同，Mach-O 平台分别为 2 和 7。只核对宿主、插件和桥接库时错误样本仍通过。扩展到所有内嵌框架后，该样本被拒绝。另三份修改分别为移除 FFmpeg、换入模拟器 FFmpeg 和残留 `kernel_blob.bin`，检查均按预期失败。

Apple 消费者工具测试 49 项通过，1 项因缺少本地历史证据跳过。消费者、归档及播放器检查脚本另有 34 项通过。

本轮只做本地未签名构建和产物核对。未执行真机安装播放、正式签名、商店上传或托管 CI 的 Flutter 3.44.0 矩阵。发布验收状态保持不变。
