# Android 网络、错误处理与会话复核

2026 年 12 月 20 日。在[首轮 32 行通过](2026-12-20-release-revalidation.md)的基础上，复核 Android 9 行。102 行中累计通过 41 行，余下 61 行仍阻止发布。Android 22 行、iOS 和 macOS 各 18 行、跨平台 3 行。其中 31 行尚未完成整组验证，30 行缺少外部条件。

[运行记录](evidence/2026-12-20-android-network-release/checks.json)包含 APK 摘要、TVS 文件清单、测试名、脱敏请求计数、重连帧数和诊断关联。[逐行声明](evidence/2026-12-20-android-network-release/acceptance/)把旧声明、原始证据和本轮复测直接绑定到同一份产品源码清单。历史真机结论只适用于原有设备和场景。

## 复核方法

核对 `be6a4599` 与产品基线 `3dad0370` 的 643 个受审文件和需求摘要，沿用[逐文件差异](evidence/2026-12-20-release-revalidation/source-review.json)中从旧产品树 `005692c4` 到当前版本的影响分析。首轮给这九行的重测意见保留在原报告中，以下为补测结果。播放器、依赖、发布检查器及其通过标准均未变。

- 在本机运行 Android JVM 测试 795 项，全部通过，含真实回环 RTMP、请求预算、回调顺序和失败回滚。持续流读取 8,402,709 字节，确认回执 7,500,000 字节。
- 使用隔离的 Android 16 API 36 arm64 模拟器，16 KiB 页面，无音频输出。通过原生仪器测试 31 项，Flutter 集成测试 37 项，另在两种 RTMP 服务上各通过 2 项。只对临时模拟器断外网，媒体来自本机回环，RTMP 使用两个 ADB 反向端口。结束时移除转发和临时包，关闭模拟器。
- Release 验证使用 TVS `a32d9588` 的 29 个实际 Dart 文件，逐一比对提交内容和临时工程。独立 arm64 测试包启用 Release 构建，使用本地调试签名。安装后比对设备与本机 APK 摘要。网络、未知错误、字幕各冷启动两次，RTMP 一次。未构建或签发正式 TVS 分发包。
- 沿用[同一源码的首轮测试](evidence/2026-12-20-release-revalidation/checks.json)，包括两套 Flutter SDK、TVS、Cast、适配器、解析器和许可证请求。该批结果不计入本轮新增用例。

## 逐行结论

| Android 行 | 当前源码验证及原证据适用范围 |
| --- | --- |
| ERR-02 | 独立查询失败后，验证直连 HLS、DASH、重定向、HLS 子资源及 DASH 分段。回环入口分别收到 0、0、4、1、1 次请求。TVS 文案、诊断编号和错误类别匹配。HTTP 403 反例仍为拒绝访问。坏线路切健康线路能出首帧并停止。保留旧电视联网解析和探测证据。 |
| ERR-03 | 两轮各覆盖 HLS 主清单、子清单、密钥、分段及 DASH 清单、索引 Range、初始化、分段。每处带鉴权拒绝一次，编号与原生日志一致。恢复权限后同一测试流程重新出帧并回到空闲。脚本和许可证由原策略回执与同源码回归覆盖。 |
| ERR-06 | MediaMTX 和 FFmpeg 分别验证握手失败、三次恢复及第四次断流。重试间隔为 500、1000、2000 毫秒，每次原会话当前公开 Surface 都收到新帧且时间前进。第四次后等待 13 秒无自动连接，显式重播以新会话出帧。两端各接受并关闭 6 个连接。另用 Release 包对 MediaMTX 验证两类 TVS 文案、编号、重试和重播。 |
| ERR-10 | 实际损坏的 SRT 替换被拒绝，原字幕仍选中且画面组件有原文字。两轮视频分别继续 1103、1116 毫秒，定位后仍有字幕。新会话能显示新字幕。旧位图错误为向 TVS 过滤函数输入的受控事件。另测 PGS 画布超限和 ASS 字体回退，检出 315 个红色像素。沿用未改字幕实现的电视位图、文件、字库和运行中错误回执。 |
| ERR-11 | 10 条混合线路跳过第 2、7 条，8 条实际请求共 20 次，摘要按顺序列前 8 条并标注省略 2 条。逐条核对原生编号。两条全部跳过时没有打开媒体。 |
| ERR-12 | 替换、停止和销毁均断开旧连接，延迟交付的拒绝无法中断新视频。另在私有插件副本注入两处异常，两轮各核对启动、播放、两次重连和 Dart 兜底，原生错误与 TVS 引用匹配。不将注入包等同于原插件。 |
| REG-API | 对照旧版本核查公开导出与 Pigeon 定义，重新生成并处理标签后的 Kotlin 和 Dart 文件逐字节一致。结合原有迁移、能力和可选适配器矩阵，复测真实 TVS 调用、延迟确认、首帧归属、公开接口和 Cast 独立依赖。 |
| REG-NET | 复测 HLS、DASH 同源、跨域及返回原域凭据，重定向上限、重试开关、鉴权拒绝和子请求。正文中断后从字节 263069 恢复一次，定位后达到 14609 毫秒。脚本取消、预算及许可证 POST 独立策略结合首轮同源码结果复核。 |
| REG-LIFE | 原生与 Dart 共同覆盖新加载抢占、候选私有帧、失败回滚、定位、延迟重配置、慢释放、停止及销毁。复测前台恢复、解码器归还、音频交接和回调顺序。脚本及密钥迟到结果结合旧记录和同源码回归复核。 |

## 失败记录和边界

普通网络给测试用的无效域名返回地址，过长域名在 URI 校验处被拒绝，单独指定回环 DNS 也遇到超时。以上尝试均未计为 DNS 通过。最终关闭临时模拟器外网，要求独立查询明确失败，并核对 Android 的 `UnknownHostException` 与 TVS 分类。另以原生可控解析失败覆盖清单和分段。这次没有新测联网权威 DNS 的 NXDOMAIN。

首次复用 Apple 测试时，断流终态断言和随后重试事件断言分别暴露平台差异。核查需求 ERR-06、Android 既有集成测试、`YlStateReducer` 及[电视回执](evidence/2026-12-02-android-mitv-distribution-dns-rtmp/rtmp.json)后，独立 Android 测试精确断言初次握手为 `network.rtmp_handshake_failed`，三次调度为 `network.failed`，终态为 `network.rtmp_disconnected`。同时要求四个不同诊断编号及每次恢复的新帧。未改变 Apple 用例。中间调度事件不提供具体断流原因，跨错误族的 REG-DIAG 仍待验证。

没有新增手机或电视实测。ERR-08、REG-DEC 和 REG-BUF 仍需合格设备上的资源、硬件解码或缓冲测量。普通 RTMP 结果不覆盖公网受信 RTMPS。正式分发、真实音频路由、物理输出、性能和远程 CI 等门槛继续保留。

## 复现入口

本轮用 Flutter 3.50.0 和 JDK 17。本机 Flutter 不能直接构建示例的旧 Gradle 配置，因此仅在隔离副本采用 TVS 的 Gradle 9.5.0、AGP 9.3.1 和 Kotlin 2.4.20，离线解析依赖。正式锁定依赖的 Flutter 3.44.0 测试见首轮报告。以下路径相对于本报告的 [evidence 目录](evidence/2026-12-20-android-network-release/)。

1. 在 Android 宿主运行 `:yl_player_android:testDebugUnitTest`，提供受控 MediaMTX 音视频、纯视频和持续流。原生测试用 AndroidJUnitRunner 按运行记录中的 7 个类执行。将 `net_gate_test.dart` 放在播放器示例 `integration_test/` 中，断开模拟器外网并保留回环，执行 `flutter test --no-pub -d <模拟器> --reporter expanded --timeout 5m --dart-define=YL_ANDROID_API=36 --dart-define=YL_ANDROID_UNRESOLVABLE_HOST=yl-net-review.invalid integration_test/net_gate_test.dart`。
2. 将 `rtmp_peer_errors_test.dart` 放在同一目录，分别用仓库 `tool/rtmp_acceptance/run.py` 和[独立 FFmpeg 服务](evidence/2026-12-02-apple-rtmp/ffmpeg_peer.py)包装示例的 Flutter 测试命令。MediaMTX 由 `YL_RTMP_PEER` 指向已校验的本机工具目录。用 ADB reverse 映射 TCP 19351 和 19352，结束时撤销这两个映射。
3. 用[准备脚本](evidence/2026-12-02-android-mitv-release-consumer/prepare.py)创建独立 TVS 工程，补齐本地 Flutter 模板的 Gradle 启动脚本和 wrapper JAR。保留原入口为 `lib/consumer.dart`，复制 [live_errors.dart](evidence/2026-12-02-android-mitv-live-errors/live_errors.dart) 到同目录。依次将 `network.dart`、`subtitles.dart`、`rtmp.dart` 作为 `lib/main.dart`。后两包带示例的 `assets/test_media/network_seek_h264_aac.mkv` 并在 pubspec 注册。最后一个入口需在上述 MediaMTX 代理运行期间启动。
4. 未知异常使用单独的新工程，运行 `python3 inject.py <工程目录>`，用[校验脚本](evidence/2026-12-02-android-mitv-unknown-error/verify_log.py)核对同一进程的 Flutter 和 YlPlayer 日志。所有 Release 工程先执行 `flutter pub get --offline`，再执行 `flutter build apk --release --no-pub --target-platform android-arm64`。核对每个入口的结束标记和逐行结果，不能只看 APK 构建成功。
