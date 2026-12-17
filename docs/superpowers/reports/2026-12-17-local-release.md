# 本地发布检查与 Android 独立应用

2026 年 12 月 17 日，基于 `ca39e895` 在 macOS 本地检查发布流程。此次改动集中在集成测试格式、独立应用和校验脚本，未改动播放器运行时代码。构建指纹、校验输入和各阶段日志摘要见[检查记录](evidence/2026-12-17-local-release/checks.json)。

## 修复与复测

- CI 固定使用 Flutter 3.44.0 和 Dart 3.12.0。首次格式检查指出六个集成测试文件。用同版本格式化后，505 个手写 Dart 文件均无差异，静态分析通过。
- 干净的 Flutter SDK 在运行原生音频测试时缺少 FlutterMacOS。首次基准工具测试有一项报错。macOS 现在先运行 `flutter precache --macos`，随后原生用例和 294 项基准工具测试通过。
- Android 独立应用原先只构建 Debug。用原测试应用构建 Release 时，三份 FFmpeg 动态库都在，但 R8 移除了未被使用的 JNI 桥接类。加入不对外导出的 FlutterActivity 后，R8 可以从应用入口追踪插件。未添加额外的保留规则。此次发现属于测试应用，无法据此判断用户应用是否曾有同样问题。

## Android 构建

使用 JDK 17、compileSdk 36、minSdk 24 和 Media3 1.11.0。独立应用调用现有 `sh tool/check_consumers.sh --android-only`，同时检查 Debug、未签名 Release 和 R8 映射。新校验器要求压缩后的 DEX 含有原名桥接类描述符，并核对 arm64-v8a、armeabi-v7a 和 x86_64 的 AOT、Flutter 引擎与 FFmpeg 库。FFmpeg 库逐一匹配仓库清单的 SHA-256。

| Flutter | AGP | Gradle | Release APK 字节数 | 结果 |
| --- | --- | --- | ---: | --- |
| 3.44.0 | 9.0.1 | 9.1.0 | 52,242,825 | 通过 |
| 3.50.0 | 9.3.1 | 9.5.0 | 51,913,337 | 通过 |

对修复前的 3.50.0 样本运行新校验器，因缺失桥接类描述符被拒绝。另用 Android Build Tools 36.0.0 的 dexdump 确认两份修复后的 APK 均有该类定义，zipalign 的 16 KiB 校验均通过。源库的 API 24 标记、架构和 JNI 导出也已核对。本轮未签名、安装或实机播放这些 Release 包。

## 发布范围

仅在隔离副本生成干净快照，复核九个包的发布预检。九个包均为零警告。直接在带修改的副本上测试时，yl_player 曾报告六个文件未提交。快照中包含这六个文件的格式修正，未关闭 Git 检查。公开 API、Pigeon 输出和 Apple FFmpeg 制品契约检查通过。制品契约检查未执行从源码重建的可复现性验证。

基础回归通过。九组 Flutter 测试共通过 2,325 项，另有 48 项在独立依赖检查中复跑，未重复计入。网络工具测试 283 项、基准工具测试 294 项、消费者与发布流程脚本回归 22 项通过。

默认 Dolby 参考套件跳过 16 项，其中两项 HEVC 解码探针已在本机单独补跑通过。其余 14 项依赖专用解析器、素材或 GPU 测试条件。另有一项 Apple 运行证据测试因缺少历史日志跳过。以上不构成 Dolby 画质验收。

本地检查没有覆盖完整托管 CI、跨平台实机矩阵和正式性能基线。发布清单保留原有状态。历史资料见[早期验收](2026-10-26-remaining-acceptance.md)和[早期合并检查](2026-10-27-remaining-main-merge.md)。
