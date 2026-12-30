# Android Widevine 渲染错误分类与恢复

2026-12-30 · Pixel 6 Pro · Android 16 / API 36 · Media3 1.11.0

**修复了渲染器先报错时丢失输出保护原因的问题。CAP-DRM 仍缺外接 HDCP 真实链路。** 本次只注入系统异常，未申请许可，未播放或读取受保护内容。

## 复现与修复

[MediaCodecRenderer](https://github.com/androidx/media/blob/1.11.0/libraries/exoplayer/src/main/java/androidx/media3/exoplayer/mediacodec/MediaCodecRenderer.java#L933-L935) 保留了原始 CryptoException。[Media3 的转换逻辑](https://github.com/androidx/media/blob/1.11.0/libraries/common/src/main/java/androidx/media3/common/util/Util.java#L2862-L2867) 将多种原因归入同一错误码 6005。旧版只看外层错误码时会丢失具体原因。若外层为解码器初始化错误，旧版还会在分类前尝试降档。

播放器沿有限异常链读取 Android 的结构化错误码，与 Widevine 驱动共用分类。已明确的会话错误优先，保留原有取消处理。只有解码器初始化失败且归类为解码器不可用时才进入降档判断。

| 证据 | 修复后的公开错误 |
| --- | --- |
| 输出保护不足或安全等级不足 | `drm.protection_insufficient` |
| 密钥已过期，或 Media3 明确给出许可过期 | `drm.license_expired` |
| 密钥尚未加载、其他许可策略限制、仅有 6005 | `drm.session_failed` |

仅凭策略错误、厂商描述或安全等级不足，均不能断言具体的 HDCP 协商结果。

## 新增测试

[结果与哈希](evidence/2026-12-30-android-drm-restriction/receipt.json) 保留了以下记录。

- 旧版 JVM 对照中，三项失败分别得到两次通用平台故障和一次解码器不可用。明确许可拒绝优先的对照通过，未重跑。JDK 21 下本次对测试进程启用 `net.bytebuddy.experimental=true` 兼容现有 Mockito 依赖。
- 修复后 JVM 只选 `YlMedia3CryptoFailureTest` 的 renderer、policy 和 decoder 前缀，三条原失败用例及新增的普通解码器恢复对照共 4/4 通过。
- 真机仅运行 `YlDrmRestrictionInstrumentedTest`。一个用例构造五种 Android CryptoException，调用 Media3 的错误转换与渲染异常工厂，再经正式分类函数和会话状态机处理。五种均落入预期错误，不允许后端回退，重复上报通用会话失败后均仅一条诊断，公开消息和诊断均无注入的厂商文本。独立 debugAndroidTest 包已卸载。该用例没有驱动实际密钥回调或模拟物理链路协商。
- 单独执行 `:yl_player_android:assembleRelease` 成功，核对 AAR 内的 classes.jar 包含新恢复判断和共用分类函数，不含设备测试类。真机结果来自原生测试包，未将其记为 Release 播放。

## 发布状态

`python3 -B tool/release_readiness/check.py` 退出 0，加 `--require-ready` 退出 1。历史候选 `38babaf8` 的 Android 记录为 29/33。相对该候选，Android 插件范围变动为三个正式源码文件和一个 androidTest 文件。普通 JVM 测试不在台账源码范围内，其哈希另列。未将旧验收迁移至新源码，未改动发布门槛。

CAP-DRM 仍需支持受保护输出的实际外接显示链路。CAP-DV-MAP 需要独立目标参考帧和容差，CAP-DV-OUT 需要杜比视界解码器及显示链路，REG-OS 需要 API 24 硬解设备补九个正向视频用例。当前 Pixel 仅连接内屏。
