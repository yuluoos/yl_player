# 小米电视拒绝受保护视频时保留在途 HLS 请求

2026-12-26，MiTV-MTTP0，Android 9 / API 28，固件 2872，armeabi-v7a。基线 `764f934b`。本轮修复一次切源导致调用方失去播放会话的问题。[修复前后真机回执](evidence/2026-12-26-android-mitv-drm-admission/receipt.json)包含两份 Release APK、样片及相关源码摘要。

## 复现和修复

使用独立 Flutter Release 应用，应用音量为零且音频焦点由宿主管理。[示例服务](../../../packages/yl_player_source_resolver/example/lib/demo_server.dart)提供 4 秒无声 HLS，在收到首个清单请求时等待。此时用同一控制器加载带 Widevine 配置的 DASH，清单和许可证均指向另一个进程内回环服务。该服务仅计数并返回 403。两次均未收到请求。

| 观测 | 修复前 | 修复后 |
|---|---|---|
| 第二个请求的结果 | drm.protection_insufficient | drm.protection_insufficient |
| 拒绝 100 ms 后的 HLS 请求 | load.cancelled | 仍在等待 |
| 放行 HLS 清单后 | 3 秒后已有会话，调用方未拿到句柄 | 返回匹配的句柄，调用 play，收到 ready 和首帧 |
| 首帧后 950 ms 的媒体位置 | 无句柄，不测 | 763 ms |
| HLS 初始化段及媒体请求数 | 5 | 5 |
| 播放失败事件 / 受保护请求 | 0 / 0 | 0 / 0 |

两次拒绝都是 command 范围、unsupported 分类、不可重试，有非空诊断编号。异常文本、提示和编号中未发现回环主机或测试路径标记，应用进程日志中未发现该标记。采样时播放器无失败状态。两次安装均已卸载，未更改电视设置。

原先[控制器](../../../packages/yl_player/lib/src/player_controller.dart)只检查适配器的 DRM 合同版本，随后取消前一个公开加载请求。[Android 适配器](../../../packages/yl_player_android/lib/src/android_player.dart)在接管新请求前就能判定设备保护能力不足，原生端仍会提交旧请求。新增[可选平台接口](../../../packages/yl_player_platform_interface/lib/src/platform/platform_player.dart)，让控制器在取消前调用 Android 已有的同步检查。直接调用适配器仍会检查，未降低 API、解码器或安全输出要求。

[自动回归](../../../packages/yl_player/test/drm_android_bridge_test.dart)通过 3 项，覆盖 API 28 保护能力不足、API 24 不支持 CBCS 和 API 35 缺少对应 DRM 方案。后两项使用模拟平台回复。复查命令如下。

```sh
flutter test --no-pub packages/yl_player/test/drm_android_bridge_test.dart --plain-name 'keeps pending clear load'
```

## 剩余整组验收

[台账](../../../tool/release_readiness/inventory.json)仍有 12 个 Android 组缺首次整组验收。电视只有 Wi-Fi 已连接。固件包含 Widevine 组件，但[生产准入](../specs/2026-09-26-drm-contract.md)需要 API 29 以上的安全视频解码器硬件证据。本次未执行许可证交换、受保护播放或物理输出测量。未重复已通过的播放场景。

| 组 | 下一步所需条件 |
|---|---|
| CAP-ABR | 可实际交接的第二条网络、其他设备档位及振荡验证。保留[已测选档结果](2026-12-26-android-mitv-ladder.md)。 |
| CAP-DRM、ERR-07、REG-DIAG | 合格保护链、获准的加密媒体和许可证服务，可控制拒绝、过期、超时和轮换，关联错误编号并核查脱敏。 |
| CAP-SUB、REG-VIEW | 受保护 HDR 字幕、物理同步与外接显示重建。 |
| CAP-DECODE、CAP-FORMAT | 其他固件、可测温控的软解设备、物理音画输出和路由。 |
| CAP-LIVE | 可信源时钟、物理光学测量及冻结的延迟和流畅性目标。 |
| CAP-DV-MAP、CAP-DV-OUT | 独立映射参考帧和容差、指定的外接 Dolby Vision 信号链与画面对照。 |
| REG-OS | API 24 真机和九个正向视频用例。 |

本轮未重写冻结源码或既有通过声明。工作区的共享控制器、平台接口、Android 适配器及独立 Darwin 改动与冻结源码存在差异，发布检查仍为 `source_changed`。
