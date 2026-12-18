# Android App Bundle 拆分包验证

基于 `0392189d`，在[本地发布检查](evidence/2026-11-30-publication/local-release-checks.json)、[Release JNI 检查](2026-12-18-android-release-jni.md)和[16 KiB 对齐检查](2026-12-18-android-release-pages.md)的基础上补测 AAB。原流程只检查通用 APK，无法发现特定系统版本或架构收到的拆分包缺库。

## 复测方法

使用 JDK 17 和 Android SDK 36。分别在两个新目录设置 `YL_CONSUMER_OUTPUT`，将 `YL_FLUTTER` 指向对应的 Flutter 可执行文件，运行 `sh tool/check_consumers.sh --android-only`。独立宿主使用当前仓库的 Android 插件和平台接口。构建 Debug APK、压缩后的 Release APK 和 Release AAB。测试宿主使用 Android Gradle 插件提供的 bundletool 1.18.3 和 AAPT2 生成未签名拆分包，输出 `consumer.apks`，并将其中的 `toc.pb` 转为 JSON。

| Flutter | Gradle / AGP / R8 | AAB 字节数 | AAB SHA-256 |
| --- | --- | ---: | --- |
| 3.44.0 | 9.1.0 / 9.0.1 / 9.0.32 | 48,113,318 | `e9eef8d07eddb8d62711f71ed9118dbf5c2fcee382318b7997e5d146700616a6` |
| 3.50.0 | 9.5.0 / 9.3.1 / 9.3.16 | 48,485,533 | `a289c5baca43fb498b0efb40b392fc79fc1bb2ca27a23ac249f840dacc812dd3` |

两轮均通过。每个 AAB 生成最低 API 为 24、29、32 的三组拆分包。每组有一个主 APK 及 arm64-v8a、armeabi-v7a、x86_64 三个原生库 APK。按设备匹配信息逐组核验，24 个 APK 均通过 `zipalign -c -P 16 4`。每个主包的 DEX 与本轮 AAB 一致，25 个 JNI 方法及字节源、内存预算回调均通过校验。每个架构包的未压缩原生库与已核验 ELF 加载段和 FFmpeg 摘要的 AAB 内容一致。两轮使用最终脚本复检，结果文件均与首次检查一致。

## 反向验证与边界

在独立副本删除最低 API 32 组 arm64-v8a 的 FFmpeg 库，又在另一份匹配清单中交换最低 API 24 组的两个 ARM 架构路径。两份样本均因对应组内容不一致被拒绝，同一构建的通用 APK 仍可通过。消费者、发布归档及播放器脚本测试 42 项通过，Apple 链接检查脚本 6 项通过。

本轮只在本机验证构建和拆包。没有上传到 Google Play、使用正式密钥签名或在设备上安装和播放拆分包。未改变正式发布验收状态。
