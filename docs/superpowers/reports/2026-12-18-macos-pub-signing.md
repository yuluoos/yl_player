# macOS 从 Pub 安装后的 Release 签名

基于 `034d54cb` 和本轮改动，使用 Flutter 3.50.0、Xcode 27.3、CocoaPods 1.17.0 复核 `0.3.0-dev.8`。历史设备范围见[已有设备验收记录](2026-11-05-remaining-device-acceptance.md)。

## 复现

修改前，9 个包的 `dart pub publish --dry-run` 均通过。按清单逐文件复制，Pub 会将 macOS 框架的顶层链接和 `Versions/Current` 展开成普通文件。相同的原始框架保留链接后可以签名，展开后单独签名报 `bundle format is ambiguous`。使用展开文件的 SwiftPM 和 CocoaPods 独立宿主均在 Release 的 CodeSign 阶段失败，报错指向 `Contents/Frameworks/YlFFmpegBridge.framework`。

## 修复与回归

SwiftPM 使用本地 ZIP 保存符号链接。CocoaPods 需要顶层动态库识别切片类型，Pub 清单保留顶层文件，排除重复的 `Versions` 目录。仅在 Mac 构建中，CocoaPods 复制切片后恢复版本目录和链接。原始 XCFramework、制品锁和签名策略均未改动。

1. 在独立仓库副本运行 `YL_PUBLICATION_LOG_DIR=<日志目录> sh tool/check_publication.sh --archives-only`。9 个包均为零警告，媒体核心包从 17 MB 增至 19 MB。旧清单已被新检查拒绝。ZIP 的 18 个条目与锁定的内容及链接一致，SHA-256 为 `9f793d7da1643731cde32213f0674eac49122b584aa08ea7cf6c0bfbee74df96`。
2. 用 `tool.verify_pub_archive.archive_files` 解析各包清单，逐文件复制播放器、平台接口、Android、Apple 和媒体核心。模板宿主使用发布示例的 `lib/main.dart`，通过本地路径引用这些独立副本。分别启用和禁用 SwiftPM，清理构建缓存并运行 `flutter pub get --offline`。构建前后 692 个文件的哈希一致。
3. macOS 12 目标执行 `flutter build macos --release --no-pub`。两个宿主均通过，CocoaPods 增量重建也通过。对两份应用及内嵌框架分别执行 `codesign --verify --strict --deep` 均成功。应用和框架都有 arm64、x86_64 切片。插件均引用 `@rpath/YlFFmpegBridge.framework/Versions/A/YlFFmpegBridge`。两份已签名的内嵌动态库 SHA-256 一致。
4. iOS 15 目标执行 `flutter build ios --simulator --debug --no-pub`。两种集成均构建成功，内嵌框架签名校验通过，插件均引用无版本目录的 iOS 动态库。iOS Pods 工程未注册 macOS 恢复脚本。
5. 仓库根目录的 Apple Flutter 测试 158 项通过，媒体核心 Swift 模块边界通过。发布归档、消费者和播放器检查 34 项通过，发布状态测试 15 项通过。

本次按 Pub 预检清单模拟安装，未向 pub.dev 发布。macOS 使用本机临时签名，未覆盖 Developer ID、公证或商店签名。iOS 仅编译模拟器版本。未改变正式发布验收状态。
