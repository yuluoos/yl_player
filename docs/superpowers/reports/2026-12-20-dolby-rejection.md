# 2026-12-20 杜比拒绝播放与诊断一致性

ERR-09 在 Android、iOS、macOS 各新增一项通过。当前 102 项中 45 项通过，
剩余 57 项。验收范围为有效输入遇到不支持的杜比配置时，播放器给出明确提示，
区分损坏文件，且不会把基础层画面当成成功播放。

## 复现与修复

两份官方 1080p Sol Levante 原片均有 6314 帧。FFprobe 读出 Profile 8、RPU 和基础层，
兼容标识分别为 1、4。文件的 `hev1` 采样项只带 23 字节的 hvcC 头，参数集在媒体包内。
[iOS 修复前](evidence/2026-12-20-dolby-rejection/ios-before.log.txt)和
[macOS 修复前](evidence/2026-12-20-dolby-rejection/macos-before.log.txt)
都先返回了 `decoder.video_configuration_invalid`，用户无法分辨文件损坏和设备能力限制。

Apple 托管回退现在对可定位的 MP4 复用原有的 HEVC 参数集探测。
只有配置头缺少参数集时才读取媒体包，保留内存上限、取消和回卷逻辑。
原有桥接层继续核对杜比元数据，遇到不支持的配置返回 `decoder.dolby_vision_unsupported`。
FEL 专用路径保持不变。

截断文件还复现了同一次失败的状态与事件诊断编号不一致。Apple 宿主现在按会话身份
复用一份已脱敏的终止错误。原生测试同时检查了重复读取、重试和下一会话的编号边界。

## 运行结果

| 目标与记录 | 原片 | 截断文件 | 同一控制器重新播放 AVC |
| --- | --- | --- | --- |
| [Android Release，API 36，16 KiB 页模拟器](evidence/2026-12-20-dolby-rejection/android.log.txt) | 5、8.1、8.4 | `container.unsupported` | 766 ms |
| [iOS Debug，模拟器 SDK 27.3](evidence/2026-12-20-dolby-rejection/ios.log.txt) | 8.1、8.4 | `avplayer.-11829` | 750 ms |
| [macOS 27.2 arm64 Release](evidence/2026-12-20-dolby-rejection/macos.log.txt) | 8.1、8.4 | `avplayer.-11829` | 750 ms |

所有列出的原片在加载时均得到不可重试的杜比解码提示，未出现首帧、当前画面或重试。
错误消息不含测试私有路径。每轮先播放本地 AVC，最后再用同一控制器验证首帧和进度。
macOS 两次未进入首个对照记录便超时，保持显示唤醒并前台启动同一构建后完整通过。
校验器拒绝超时、缺少结束标志、混合多次运行或修复前的日志。

[样片出处、散列、构建和测试清单](evidence/2026-12-20-dolby-rejection/checks.json)
与[复测方法](../../../tool/dolby_reference/README.md)随本次记录保存。原片由 Dolby 发布，
本次没有转码或提交媒体。运行使用 Flutter 3.50 临时依赖解析结果。主演示应用的
Gradle 9.1.0 和 AGP 9.0.1 低于该版工具最低要求，改用 9.5.0 和 9.3.1。
另以 CI 固定的 Flutter 3.44.0 和仓库原锁文件构建 arm64 Release，仅验证编译。
该版本在调试插件注册表上直接用 `--no-pub` 构建曾报缺少 IntegrationTestPlugin，
采用标准 Release 构建重新生成注册表后通过。

原生测试通过 Android 31 项、iOS 47 项、macOS 28 项。Dart 错误和脱敏单测通过 63 项。
杜比 Python 套件通过 114 项，16 项因可选研究依赖或实验开关跳过。
[源码差异复核](evidence/2026-12-20-dolby-rejection/source-review.json)
保留前 42 项的原始验收依据，只重跑了本次变更相关的测试。

本轮没有 Android 或 iOS 真机复测。Android 的 Profile 7 由选路策略测试覆盖，
Apple 的 FEL 元数据错误由原生管线测试覆盖，均未跑新的 Profile 7 原片端到端测试。
CAP-DV-MAP、CAP-DV-OUT 和 REG-DIAG 继续开放。仍需独立参考画面与容差、
实际输出链以及包括授权 DRM 在内的完整错误矩阵。
