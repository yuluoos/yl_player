# Android ERR-07 许可错误整组验收

2026-12-29 · Pixel 6 Pro · Android 16 · arm64 Release

Android ERR-07 在候选 `5d5605b7` 通过。拒绝、明确过期和超时分别报告，普通许可 HTTP 失败不会推断为过期。Android 已通过 25/33，剩余 8 组。这次没有关闭 CAP-DRM 或 REG-DIAG。

## 判据与实测

按[错误信息表 ERR-07](../specs/2026-09-20-playback-expansion-requirements.md)核对 8 次不同错误的类别、作用域、重试标志、公开字段和诊断编号。仅最后两条 HTTP 反例为新真机测试。其他记录来自各自修复阶段，未重播已通过的用例。

| 条件 | 证据及结果 |
| --- | --- |
| 提供方真实 401 | [Shaka 拒绝](2026-12-29-android-pixel-renewal-faults.md)只请求一次。命令返回 `drm.license_denied`，原生诊断编号一致，未发布会话或视图。 |
| 替换候选收到 403 或超时 | [已播放会话](2026-12-29-android-pixel-provision.md)保留，进度继续增加。两次命令分别返回 `drm.license_denied`、`drm.license_timeout`。不据此声称无缝切换。 |
| 系统明确过期 | [30 秒不可续期策略](evidence/2026-12-29-android-pixel-provision/observations.json)在 30.948 秒收到唯一 `drm.license_expired` 事件。事件和失败状态中的会话、诊断编号一致。 |
| 续期和不同密钥交接的超时 | [续期阻断](2026-12-29-android-pixel-renewal-faults.md)及[跨段异密钥](2026-12-29-android-pixel-rotation.md)各产生一次 `drm.license_timeout`，原生诊断、事件和失败状态相符。后者停在媒体位置 12.046 秒。 |
| 普通 HTTP 410 | [记录](evidence/2026-12-29-android-err07-unified/http410.json)一次 POST，加载后 383 ms 返回 `drm.license_failed`。 |
| 普通 HTTP 503 | [记录](evidence/2026-12-29-android-err07-unified/http503.json)一次 POST，加载后 376 ms 返回 `drm.license_failed`。 |

两条新反例都由[回环服务](evidence/2026-12-29-android-err07-unified/observe.py)接收系统生成的请求后直接返回错误。使用本地已有的加密视频轨，静音运行，许可客户端与产品完全一致。未向外部服务发请求，未预配设备，未记录请求体、密钥、许可证或受保护像素。未发布会话、未发送播放失败事件、没有重试。清理临时应用和转发后退出。两次共 545 行进程日志未命中受测凭据、地址、数据或测试标记。Media3 每次有 9 行异常栈匹配，播放器标签为零。此项仍由 REG-DIAG 追踪。

## 公开提示与源码复核

[公开提示](../../../packages/yl_player_platform_interface/lib/src/diagnostics/safe_diagnostics.dart)补充超时后的连接和许可服务检查建议。此处为共享 Dart 文案，Android 桥接按错误码重新取固定消息。未改原生码表、重试或授权策略。[新增测试](../../../packages/yl_player_platform_interface/test/failure_test.dart)在修改前因缺少超时建议失败，修改后通过，定向静态分析无问题。[测试包](evidence/2026-12-29-android-err07-unified/builds.json)在文案变更前开始构建，真机证据只判定错误语义和脱敏，最终建议由 Dart 测试验证。

以已提交的 `8a8a5b61` 加这一处文案构成候选。对比上次冻结的 `9bc29e36`，共 659 个产品文件，23 个新增或变动。工作区同期已有的 Apple HLS、示例和测试改动均未纳入。当前源码与候选不同会使既有通过项按 `source_changed` 阻塞，不能据此发布。

- Android 复核单独的保护清单准入、硬件安全会话、密钥请求总期限、系统显式过期、迟到回包、预申请失败接管与停止清理。原单描述及异密钥跨段失败分别由既有记录证明。多描述路径另有[轮换](2026-12-29-android-pixel-entitlement.md)与[切轨](2026-12-29-android-pixel-tracks.md)正向对照。未改普通 DASH 的时间轴装饰、RTMP 链路或媒体重试策略。
- 共享许可客户端的握手取消负责收尾延迟到达的套接字。401/403 的拒绝分支、非拒绝 HTTP 分支及超时预算保持分离。Android 插件 161 个文件及播放器 Dart 库 59 个文件均与测试副本逐一核对。
- 已提交 Apple 差异按[恢复交接](2026-12-29-apple-hls-cycle.md)和[暂停复用](2026-12-29-apple-hls-retain.md)复核。保留已检查的原始条件及范围，HLS 的重复传输和卡顿仍未列为通过。未重跑 Apple 用例。
- [逐行记录](evidence/2026-12-29-android-err07-unified/source-review.json)保留 57 份原声明的检查、附件和摘要，另加本轮源码复核。受 1000 条索引限制，移除无行直接引用的旧 AV1 720p 分数帧率报告索引，原文件和摘要仍由验收附件直接校验。

## 离线核对

以下命令从本地 Git 历史读取产品文件，在临时目录还原候选，再运行原发布检查器。无需手机或网络。候选通过 58/102，18 项未完成整组验收，26 项缺外部条件。

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-29-android-err07-unified/verify.py --isolated
python3 -B tool/release_readiness/check.py
```
