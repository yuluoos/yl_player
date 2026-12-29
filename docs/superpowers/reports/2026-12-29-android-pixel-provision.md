# Pixel 6 Pro 的 Widevine 设备预配与受保护播放

2026-12-29 · Android 16 / API 36 · arm64 Release · 从 `b1fc6ed4` 继续

**设备预配成功，官方 CENC、CBCS 视频出首帧且可定位。** 修复了同一许可证续期时停在 4.158 秒的问题。修复版观察至 45.648 秒，44 次逐秒采样均在播放且进度递增。手机直连两台 Google 主机都出现超时，成功用例通过 USB 转发加密连接。未验收公网直连稳定性、物理屏幕或其他应用的预配状态。

## 验证条件

沿用[上轮的媒体和用例](2026-12-28-android-pixel-widevine.md)以及 [Media3 官方测试策略](https://github.com/androidx/media/blob/release/demos/main/src/main/assets/media.exolist.json)。只播放加密视频轨，无音频、无受保护画面截取。独立应用原位更新，所有播放使用同一包名。已卸载应用并确认移除 48932、48933、48934 三个 ADB 映射。系统证书由 Android 管理，卸载后是否保留未复核。

1. 新增原生宿主入口 `YlWidevineProvisioning.provisionIfRequired()`。宿主征得同意后在工作线程调用。系统已有合格会话直接返回，只有 [MediaDrm](https://developer.android.com/reference/android/media/MediaDrm) 打开硬件安全会话时要求预配，才按 [Media3 的 JSON 请求格式](https://github.com/androidx/media/blob/release/libraries/exoplayer/src/main/java/androidx/media3/exoplayer/drm/HttpMediaDrmCallback.java)访问 Google 证书端点。禁止重定向，限制请求和响应大小，完成后重开并检查实际安全级别。普通播放不自动预配。
2. 直连返回 `NETWORK_FAILED`。首次启动等待窗口绘制超时，通过该进程的测试标记取回结果。手机 TCP 探测超时，Mac TLS 可达。经授权用[单次 CONNECT 转发](evidence/2026-12-29-android-pixel-provision/tunnel.py)重试，返回 `PROVISIONED`。临时进程恢复原代理选择器，随即撤销此映射。
3. 官方许可直连在加载后 10.538 秒返回 `drm.license_timeout`，无已发布会话。设备 TCP 探测也超时。经授权只在测试副本中改变[许可 TCP 连接目的地](evidence/2026-12-29-android-pixel-provision/transport.diff)，[回环转发](evidence/2026-12-29-android-pixel-provision/license_relay.py)固定到官方许可主机。手机仍使用原域名、TLS 验证和原有许可客户端。没有改系统网络、信任设置或产品 Dart 传输，没有保存请求体、证书和许可证。

## 真机结果

[逐次观察](evidence/2026-12-29-android-pixel-provision/observations.json)中的时间来自测试应用。播放成功要求首帧回调、同一会话的受保护视图、硬解码器 `c2.exynos.h264.decoder.secure` 和持续进度。停止后会话和视图均清空。

| 场景 | 结果 |
| --- | --- |
| CENC | 进度 1097 ms，暂停定位至 8 秒后继续至 9081 ms |
| CBCS | 进度 1126 ms，暂停定位至 8 秒后继续至 9124 ms |
| 新候选收到本地 403 / 无响应 | 各接收一个真实 challenge。命令分别返回 `drm.license_denied` 和 `drm.license_timeout`，原会话随后继续推进。候选加载期间进度明显放缓，未证明无缝切换 |
| 在途取消 | 回环服务接收 challenge 后停止，返回 `load.cancelled`，没有残留视图和会话 |
| 官方 30 秒不可续期 | 30.948 秒收到唯一 `drm.license_expired` 事件，状态与事件的会话、诊断编号一致，均不可重试 |
| 官方 20 秒可续期，旧版 | 首次续期期间停在 4158 ms，连续 15 次采样处于缓冲，最终收到 `network.failed`。可见的前三次许可传输均已返回 |
| 同一续期场景，修复后 | 1 次初始许可及 9 次后续传输均成功。最后一次在 47.076 秒返回。停止前播放位置 45648 ms，44 次采样中未观察到缓冲 |

旧状态机对所有请求一律撤销已确认的可用状态。相同密钥续期后系统未必再次发出可用通知，导致 Media3 一直等待。现在只有系统明确报告续期且此前已经可用时才保留原状态。初次加载、待定、新密钥仍须明确可用通知。过期、输出受限、失败和超时均会撤销授权状态。修复后只重测了失败的续期场景。

## 证据与边界

[9 条新增 JVM 测试](evidence/2026-12-29-android-pixel-provision/tests.json)通过。初次端点隔离测试的模拟会话错误进入已就绪状态，修正后只重跑该条。旧版故障与续期的计时日志因单行长度截断，只保留完整字段。故障场景的终态从原日志取回，媒体范围列表不完整。修复版分行记录，未丢失计时。脱敏核对范围为播放器公开错误及测试标记。

[构建摘要](evidence/2026-12-29-android-pixel-provision/builds.json)以冻结清单 `9bc29e36` 叠加 Android 插件产品文件，预配版 `fc2913bb`，续期版 `6960d649`。核对最终插件 161 个文件，摘要未包含并行 Apple 修改、文档和测试宿主的传输差异。各 APK 单列散列。三个 Dart 差异均基于上轮 public.dart.template。构建摘要的 SHA-256 为 `7fa55f2cc496ce8e99caf2400d59b974e4a30eda59d47f82203879133b56276b`。

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-29-android-pixel-provision/verify.py
```

CAP-DRM 仍缺真实密钥轮换、跨段、切轨、后台恢复、字幕及物理输出保护。ERR-07 的拒绝和受控超时来自本地服务，仍需提供方拒绝和轮换证据。REG-DIAG 还需核对提供方故障及全链路日志脱敏。保留原冻结验收声明，未新增整组通过声明。
