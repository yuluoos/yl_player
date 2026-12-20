# Android ERR-01 · TVS 网页误导入与订阅恢复

本次 Android 订阅验收范围经确认仅含 TVS，与 [P05 任务 2](../plans/2026-09-26-remaining-05-live-business.md) 一致。对照 [ERR-01 需求](../specs/2026-09-20-playback-expansion-requirements.md)复核后，该行通过。播放器基线为 `0ea7e9d1`，产品源码指纹为 `407314b5`。TVS 修复提交为 `efc3b72f`，基于 `54a642a1`。其工作区独立于播放器仓库，交付时需要包含 TVS 修复。[验证回执](evidence/2026-12-20-android-tvs-subscription/verification.json)记录了具体文件、锁文件和安装包的 SHA-256。

## 故障和修复

TVS 先判断正文是否为网页，再查找 TXT 频道分组。原判断只识别文档声明和少数根标签。登录页以 `<title>` 开头或响应为 `<div>` 片段时，正文中两行频道示例就能触发误导入。首次添加会保存示例，刷新会覆盖旧频道。

修复位于 TVS 的 `lib/utils/live_source_parser.dart`。添加、刷新和直接解析共用正文识别。跳过 BOM、注释和 XML 声明后，识别省略根标签的网页，同时保留 `<News>,#genre#` 这样的 TXT 分组。错误沿用现有解析阶段提示及参考编号，不依据响应类型推测链接已过期。该判断以正文开头为依据，不负责从任意混合文本中提取 HTML。

原 127 项测试通过。增加 9 项，修复前 8 项失败，另 1 项保护合法 TXT 分组。修复后 136 项全过，Flutter 分析无问题。覆盖新建及已有存储、刷新失败后的文件内容逐字节相同、重开恢复、同地址重试、批量刷新、提示脱敏，以及 M3U、TXT 和 JSON 对照。

## Release 验证

在隔离副本使用 Flutter 3.50.0、JDK 21、NDK 28.2.13676358 和[已核对的 Node 候选库](2026-12-20-android-tvs-16k.md)。首次用 `--no-pub` 配置临时工程，注册文件仍含测试插件，Java 编译失败。重新执行 `flutter build apk --config-only --release --split-per-abi` 后确认注册文件不再包含该插件、锁文件未变化。离线 Gradle 分架构构建，禁用 Crashlytics 映射上传。

三个 APK 均通过本地调试签名验证、ZIP 对齐、R8 与 25 个 JNI 方法及回调检查。按 TVS 既有规则检查 64 位库和 armv7 的 Node、FFmpeg，另核对解析器映射和 8 个动态函数。仅在 API 36 arm64 模拟器安装，系统页为 16384 字节，`pageSizeCompat=0`，安装包散列与构建输出一致。

无默认外网连接。通过 ADB 回环转发，固定地址 `http://127.0.0.1:17986/local.m3u` 依次返回以下 HTTP 200 内容。每份网页的 pre 区块均有 `Examples,#genre#` 及名为 Fake 的频道行。

| 响应 | TVS 行为 |
| --- | --- |
| BOM、注释和混合大小写的 title，类型为 text/html | 提示本次返回网页、未添加订阅，列表为空 |
| 两个频道的 M3U | 同地址添加成功 |
| div 片段，类型为 application/vnd.apple.mpegurl | 提示未更新频道，冷启动仍显示 Gate 1、Gate 2 |
| 完整 HTML 文档，仍标为 M3U | 刷新被拒绝，保留两个频道 |
| 三个频道的 M3U | 刷新成功，再次冷启动仍显示 Gate 1、Gate 2、Gate 3 |

三次失败均提供检查内容或稍后重试的建议和独立参考编号。没有写入 Fake。核对完毕后撤销回环转发，关闭临时服务和模拟器。

## 证据边界

复核了 [MiTV](evidence/2026-12-02-android-mitv-distribution-err11-err01/results.json)、[OPPO CPH2065](evidence/2026-12-02-android-cph2065/tvs-subscription.json)、[API 24 分发包](evidence/2026-12-02-android-api24-arm64/tvs-distribution.json)以及 [API 36 分包](evidence/2026-12-20-android-tvs-16k/subscription.json)的既有记录。这些记录支持原网页提示、频道保留与恢复行为。新增片段用例在本轮自动测试及 arm64 模拟器验证，未在旧真机上重跑。本轮未播放频道、使用正式签名或上传应用。正式宿主采用候选库、最终签名制品和 CI 的验收仍独立保留。
