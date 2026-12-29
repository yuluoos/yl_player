# Android DASH / Widevine 公开样片准入修复

2026-12-28 · Pixel 6 Pro · API 36 · arm64 Release · 起点 `0065a20d`

**两处播放器阻塞已修复。** 官方加密样片从只读到 MPD 推进到读取视频初始化数据和首个媒体范围。系统随后要求 Widevine 设备预配，未获得授权播放。CAP-DRM、ERR-07 和 REG-DIAG 保持开放。

## 公开测试输入

[AndroidX Media3 官方示例目录](https://github.com/androidx/media/blob/release/demos/main/src/main/assets/media.exolist.json)列出了加密 DASH 测试流及配套许可策略，包括可续期和 30 秒到期策略。[Shaka 公开用例](https://github.com/shaka-project/shaka-player/blob/main/docs/tutorials/license-server-auth.md)另有一套测试服务。[Axinom 官方测试集](https://docs.axinom.com/general/tools/test-vectors)提供多密钥和多段候选，本轮未接入。

| 公开 MPD | 本轮覆盖 |
| --- | --- |
| [Media3 AVC CENC](https://storage.googleapis.com/wvmedia/cenc/h264/tears/tears.mpd) | 清单 HTTP 200，视频轨 70,859,877 字节，真机校验 |
| [Media3 AVC CBCS](https://storage.googleapis.com/wvmedia/cbcs/h264/tears/tears_aes_cbcs.mpd) | 清单 HTTP 200，视频轨 71,046,344 字节，真机校验 |
| [Media3 加密与明文交替](https://storage.googleapis.com/exoplayer-test-media-1/widevine/tears_enc_clear_enc.mpd) | 仅确认清单 HTTP 200，未验证跨段或密钥轮换 |
| [Shaka Widevine](https://storage.googleapis.com/shaka-demo-assets/sintel-widevine/dash.mpd) | 仅确认清单 HTTP 200 |

[样片摘要](evidence/2026-12-28-android-pixel-widevine/media.json)区分原始 MPD、派生 MPD 和两份加密视频。按[回环服务](evidence/2026-12-28-android-pixel-widevine/media.py)只保留清单的最低码率 AVC 表示和原保护描述。视频字节未改，未下载音轨。设备通过 USB 回环 HTTP 读取媒体，许可端点使用官方 HTTPS 地址。没有截取受保护画面，没有保存设备请求、许可证、证书或媒体到仓库。

## 复现和修复

[计划](evidence/2026-12-28-android-pixel-widevine/plan.json) · [逐次记录](evidence/2026-12-28-android-pixel-widevine/observations.json) · [汇总](evidence/2026-12-28-android-pixel-widevine/results.json)

1. 基线 CENC 在 217 ms 返回 `container.unsupported`。只请求 MPD。[受保护路径](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlMediaSourceFactory.kt)已提供 DRM manager，但[解析器](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlDashManifestParser.kt)仍在预检拒绝所有 ContentProtection，并在解析后拒绝所有初始化信息。现在仅受保护路径使用同一管理器检查表示的加密模式和方案，跳过明文音视频窗口装饰。保留明文拒绝、清单资源上限、静态约束、来源继承和获取密钥时的二次检查。
2. 同一清单随后在 200 ms 返回 `drm.protection_insufficient`。单独的诊断包只记录查询类型及数量，确认安全 AVC 非隧道候选有一个，额外的隧道能力查询为空。[安全解码器选择](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlProtectedCodecSelector.kt)现在对可选隧道返回空列表。正常安全查询仍拒绝空结果，无法使用普通解码器替代安全硬件。
3. 移除诊断代码后，CENC 读到 0–1902 和 1903–395669 字节，CBCS 读到 0–1934 和 1935–400269 字节，均为 HTTP 206。两者分别在 306、322 ms 收到 `drm.provisioning_required`，错误为命令级、不可自动重试，无已提交会话和保护视图。另测官方许可主机 TLS 可连接。该连接未申请许可证。
4. [Android MediaDrm](https://developer.android.com/reference/android/media/MediaDrm) 的设备预配与内容许可交换分开。此轮未更改设备证书，未验证受保护首帧、授权成功、续期、拒绝、超时、到期或轮换。测试包已卸载，USB 端口映射已撤销。

## 验证边界

[75 条不同的 JVM 用例](evidence/2026-12-28-android-pixel-widevine/tests.json)最终通过。首轮 49 条中 48 条通过，新增清单测试缺少 Android 日志桩，补齐后通过。另有一条新工厂测试初次未被 JUnit 识别，修正返回类型后单独运行通过。Release 探针分析有 Material 导入弃用和条件分支括号两条提示。未改动宿主产品。

[构建记录](evidence/2026-12-28-android-pixel-widevine/builds.json)按冻结清单 `9bc29e36` 加 3 个 Android 产品文件计算候选 `18cba1a7`，最终插件副本的 160 个文件逐一核对。未把并行 Apple 修改并入候选，也未迁移 57 项历史声明。核验构建记录 SHA-256 为 `bb3c51370099a4e3f85d534197d797d940d09cb3c343386fc9bc3d0dbca9a78a`。以下命令不访问设备或网络。

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-28-android-pixel-widevine/verify.py
```
