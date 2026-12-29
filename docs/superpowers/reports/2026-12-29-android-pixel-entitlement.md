# Android Widevine 双保护描述和分片密钥轮换

2026-12-29 · Pixel 6 Pro · Android 16 · arm64 Release · 基于 `926bb371`

## 目标和限制

只跟进[上次在申请许可前返回 drm.unsupported 的样片](2026-12-29-android-pixel-rotation.md)。复用 [Shaka 官方轮换样例](https://github.com/shaka-project/shaka-player/blob/main/demo/common/assets.js#L794-L806)的加密 AVC 视频，移除音频，在本机提供同一份 21 秒 DASH 清单。未改动初始化段和视频分片。手机通过 USB 转发与 Google 测试许可服务建立 TLS。未重新预配设备，未读取受保护画面，未保存许可请求、响应、密钥或密钥标识。

[样片检查和真机采样](evidence/2026-12-29-android-pixel-entitlement/observe.py)核对七个 3 秒分片各自携带两份不同的 Widevine PSSH。前两片使用默认描述，后五片各有一个 seig 分组，每组覆盖 72 个样本。tenc 和五份分组共六个不同标识。许可请求次数、分片交接次数和实际标识变化次数分别统计。

## 修复与验证

1. 参考 [Media3 FrameworkMediaDrm](https://github.com/androidx/media/blob/release/libraries/exoplayer/src/main/java/androidx/media3/exoplayer/drm/FrameworkMediaDrm.java#L384-L413)的多描述处理。仅允许同类型且许可地址一致的完整 Widevine PSSH 按顺序合并。总大小限制为 1 MiB。许可地址由调用方配置，仍要求系统密钥可用和安全硬解。
2. [仅修复描述](evidence/2026-12-29-android-pixel-entitlement/trial.json)后能播完，但 6 次分片交接时才陆续申请许可，后续传输耗时 1115–1390 ms。播放器一直显示 playing，渲染帧数却在交接时停止增长，最终只有 377 帧。
3. [初版调度](evidence/2026-12-29-android-pixel-entitlement/next.json)只有 363 帧。短时诊断显示已记录全部 7 个分片的起点，但单 Period 时间轴对外暴露的标识和内部队列不匹配。修正后，单段仅允许从唯一活动视频会话确定内部标识，多个候选时跳过。多段继续匹配时间轴标识。下一份描述必须属于同一完整 MediaPeriodId 和视频轨，在按倍速折算的 4 秒窗口内才预申请。预申请沿用原有资源上限和失败处理，正式接管复用在途或已完成的结果。
4. [单段标识修正](evidence/2026-12-29-android-pixel-entitlement/fixed.json)后，同一视频完整播放至 21.008 秒，7 次许可均返回且系统报告密钥可用，安全硬解渲染 500 帧。不过最后一次许可耗时 3076 ms，超过单片时长，在 17.915 秒采到 buffering。
5. 最终调度在紧邻分片的密钥已可用后，允许继续为 4 秒窗口内的下一片准备许可。最多预备两个会话，沿用每个管理器四会话上限。前一个预申请还在等待或遭到拒绝时不会越过它发请求。

## 片尾慢许可复测

[最终版本记录](evidence/2026-12-29-android-pixel-entitlement/tail.json)从 12 秒起播，覆盖 15、18 秒两个轮换点，未重跑前段。测试宿主只给第三次成功的真实许可传输补足等待时间，实测 3100.874 ms。第 3 次申请出现在 13.862 和 14.123 秒两次采样之间，系统报告可用后的第一条采样是 17.402 秒。三次请求均成功，未出现会话失败。安全硬解 `c2.exynos.h264.decoder.secure` 播至 21.005 秒，9 秒共渲染 216 帧。起播后约 250 ms 间隔的采样未发现缓冲或帧计数停滞。

以上是分阶段证据，完整 21 秒与最后 9 秒分别对应两次修复。渲染计数不能证明屏幕像素内容，也不代表其他设备、长播或任意网络条件下的表现。CAP-DRM 仍缺受保护切轨、字幕和外接输出保护，保留未通过状态。

## 离线复核

[构建记录](evidence/2026-12-29-android-pixel-entitlement/builds.json) · [临时宿主和采样差异](evidence/2026-12-29-android-pixel-entitlement/trace.diff) · [离线断言](evidence/2026-12-29-android-pixel-entitlement/verify.py)

核对 161 个 Android 插件文件。候选 `79633afb` 相对 `e8ba6db6` 修改播放时钟与 DRM 管理器。新增 7 条定向 JVM 测试分阶段通过，覆盖多描述、v1 边界、队列隔离、慢许可、取消和拒绝。未重跑历史已通过场景。每次临时安装均已卸载并清理本轮转发。构建记录 SHA-256 为 `71e5e7ba61b55fd0fc1879168941bc4f23c4ecd2de431d5005c0e068689efd8e`。

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-29-android-pixel-entitlement/verify.py
```
