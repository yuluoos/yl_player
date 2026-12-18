# 发布包内容和独立示例验证

2026 年 12 月 17 日，基于 `c4b631bf` 和本轮修改，用 Flutter 3.44.0、Dart 3.12.0 在隔离副本复核。未上传制品。输入文件、九个包和 APK 的指纹见[检查记录](evidence/2026-12-17-pub-archives/checks.json)。每个包的内容指纹取自发布预检所列文件，按路径排序，将路径和文件 SHA-256 组成紧凑 JSON 对象后再取 SHA-256。

## 发布包

原来的 `yl_player` 预检为零警告，仍包含本地 TLS 测试用的 `server.key` 和证书。示例工程的清单引用已排除的媒体，集成测试也引用了未打包的辅助代码。仓库中保留这些测试和完整示例。发布包只保留示例入口和用法说明，移除了测试密钥的 `false_secrets` 例外。

在隔离副本内为包改动创建干净快照，运行 `sh tool/check_player_v2.sh --full --stage publication`。九个包全部零警告。主包从 512 个文件降至 67 个，预检报告的压缩大小从 3 MB 降至 137 KB。新检查能够拒绝上次的主包清单，并校验 Android 三个 ABI 的 FFmpeg 库、重建输入、R8 规则、Apple 三个平台的框架二进制及相应声明文件的完整路径。

## Android 独立示例

用 `flutter create` 创建 Android 应用。根据预检输出逐文件复制主包、平台接口、Android、Apple 和媒体核心五个包，用本地路径解析这些依赖，将打包的 `example/lib/main.dart` 原样复制到应用。静态分析通过，Release APK 为 64,218,672 字节。构建使用模板调试签名，minSdk 24，targetSdk 36。验证了启动入口、网络权限、R8 映射、DEX 中的 JNI 类定义、三个 ABI 的库摘要和 16 KiB ZIP 对齐。

此次验证不覆盖从 pub.dev 下载、正式签名、安装或实机播放。

## 托管 CI

- [第 214 次运行的基础检查](https://github.com/yuluoos/yl_player/actions/runs/50033727866/job/154237927833)发生在旧提交 `ca39e895`。六个格式差异已在上轮修复。本轮将依赖解析放在格式检查前，确保全新检出时可以加载分析配置。
- [同次运行的 iOS 集成任务](https://github.com/yuluoos/yl_player/actions/runs/50033727866/job/154237927963)完成构建和安装后，两次启动各超时 60 秒，均未返回 PID。中间查询启动状态成功，最后终止应用也超时。只在 GitHub 托管任务首次启动超时且无完整 PID 时，重启该任务选定的模拟器并重试一次。脚本回归覆盖重试成功、再次超时、已有 PID 和本地设备保护。尚未在托管运行器上复验。
- [第 213 次运行的基础任务](https://github.com/yuluoos/yl_player/actions/runs/49865522969/job/153661629797)因 macOS 托管运行器容量不足未能启动。保留完整矩阵的成功要求。

本地 `sh tool/check_player_v2.sh --quick --stage common` 通过。505 个 Dart 文件格式无差异，静态分析、公开 API、Pigeon 输出和已有 Apple FFmpeg 制品检查均通过。九组 Flutter 测试共通过 2,325 项，另有 48 项在独立依赖环境复跑。默认 Dolby 参考套件跳过 16 项，Apple 历史运行证据套件跳过 1 项。原生测试编译期间仍有 Swift 警告，包括新 SDK 下的 `NWError.wifiAware` 分支提示。

发布清单继续保留原验收状态。正式发布仍需当前源码对应的完整托管 CI、独立应用和性能基线证据。
