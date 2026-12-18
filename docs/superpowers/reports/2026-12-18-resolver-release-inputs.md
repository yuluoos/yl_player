# 源解析器的增量 Release 构建

基于 `5a41446b`，接续 [Android 拆分包验证](2026-12-18-android-split-playback.md)。本轮额外引入可选源解析器和投屏插件，检查宿主从发布包编译原生库的过程。此前的 [ABR 和直播记录](2026-09-26-remaining-04-abr-live.md)仍保留，本轮未复测网络播放。

## 复现与修复

在仓库外创建 Flutter Android 宿主，按 `tool.verify_pub_archive.archive_files` 读取九个包的 Pub 预检清单，逐文件复制到独立目录。通过本地路径覆盖解析这九个包。使用解析器发布示例的 Dart 入口和媒体文件，沿用 `tool/consumer_fixtures/android` 中的 Gradle 脚本。环境为 Flutter 3.50.0、JDK 17、Gradle 9.5.0、NDK 28.2.13676358。

1. 运行 `flutter pub get --offline`，在宿主 android 目录执行 `./gradlew :app:buildReleaseSplits :app:assembleRelease`。首次构建成功。
2. 仅在临时副本的 `src/yl_script_runtime.h` 和 `src/cryptojs/crypto_js.inc` 末尾分别加入 C 编译错误。每次单独改动后运行 `:app:compileFlutterBuildRelease` 都成功。两处错误同时存在时，完整的 APK 和 AAB 增量构建仍在 1 秒内成功，APK 摘要与原包相同。
3. 查看钩子输出的 `dependencies` 和 Flutter 的 `flutter_build.d`。CBuilder 已登记 C 源文件及 QuickJS 包含目录，漏掉了相对 `yl_script_runtime.c` 目录引用的两个输入。构建钩子现将两者加入依赖。未关闭缓存或改变原生代码。
4. 用修复后的钩子预热构建，确认两条路径进入依赖文件。再次逐一加入错误，每次均从正常构建开始，两个 Release 构建分别因对应文件的编译错误失败。恢复输入后 APK 和 AAB 均构建成功。正确输入的 APK 摘要与修复前一致。

## 发布文件与产物

在独立干净快照运行 `sh tool/check_publication.sh --archives-only`，九包均为零警告。核对宿主引用的 978 个发布文件，内容均与快照一致。归档检查新增解析器构建钩子、Dart 绑定、原生源文件、嵌入数据、QuickJS 清单列出的文件及许可证。九个错位样本修复前均被放行，修复后均被拒绝。

| 产物 | SHA-256 |
| --- | --- |
| 未签名 Release APK | `8ecf271a6507d0f3bd9a857fad796fd843839b4354bcb042a117508435667a31` |
| Release AAB | `9873c71299e36845ae4ef3fc1316cee9dacf9e2e3f2fbef66fdc3f28e266c90e` |

使用现有 Android 校验器核对 R8、JNI、12 个共享库的 ELF 加载段及 12 个拆分 APK。APK、AAB 和三个主拆分包的 `NativeAssetsManifest.json` 均为三个架构正确映射 `libyl_script_runtime.so`。用 NDK `llvm-nm` 核对 arm64-v8a、armeabi-v7a 和 x86_64 的动态导出，各自均有 Dart 绑定声明的 8 个符号。各架构在 APK 与 AAB 中的解析器库逐字节相同。R8 映射含投屏插件。

macOS 原生构建依赖、运行时和清理测试 22 项通过。新测试在旧钩子上报告两处缺失，已接入 macOS 基础检查。归档、消费者及播放器工具测试 47 项通过，发布清单测试 15 项通过。此次仅验证本地构建和测试，未安装新包、执行真实投屏、运行托管 CI 或进行正式签名与发布。
