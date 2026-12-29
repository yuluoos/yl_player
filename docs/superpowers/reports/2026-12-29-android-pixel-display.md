# Android 受保护视频在不安全副屏上误报挂载成功

2026-12-29 · Pixel 6 Pro · Android 16 / API 36 · arm64 Release · 基于 `f8465c85`

**已修复不支持受保护输出的显示器仍收到成功回执的问题。** 这次只补 CAP-DRM 和 REG-VIEW 的拒绝路径。外接 HDCP 协商、受保护 HDR 画面与字幕仍未验收。

## 复现与复测

使用 Android 的私有虚拟显示器，在 Presentation 窗口中挂载正式的受保护视图。只显示该应用自己的内容，未镜像手机屏幕。每次先申请虚拟副屏挂载，销毁副屏，再为同一播放器编号创建新的内屏会话，检查上个会话是否妨碍后续挂载。

| 版本 | 副屏两项保护标志 | 副屏回执 | 调用输出端挂载次数 | 随后新建的内屏会话 |
| --- | --- | --- | ---: | --- |
| [修复前](evidence/2026-12-29-android-pixel-display/before.txt) | 均无 | 11 ms 成功 | 1 | 5 ms 成功 |
| [修复后](evidence/2026-12-29-android-pixel-display/after.txt) | 均无 | 5006 ms 保护不足 | 0 | 4 ms 成功 |

两次内屏会话均具备两个标志，输出端各挂载和同步分离一次。每个版本运行一次。计时从请求挂载到原生回执，包含系统调度，不能用来估算视频起播延迟。

[探针源码](evidence/2026-12-29-android-pixel-display/DisplayProbe.kt.template)使用实际 DisplayManager、SurfaceView、视图工厂和注册表，以计数端口替代 Media3 工作线程。探针只在原生错误恰为 `DRM_PROTECTION_INSUFFICIENT` 时记录 `rejected`。日志中的 `failures` 和 `correctKind` 单独描述异步引擎失败事件。初次挂载由命令返回拒绝，未额外触发引擎失败事件。

[构建与用例摘要](evidence/2026-12-29-android-pixel-display/receipt.json)记录临时包和输入文件摘要。宿主使用独立包名与调试签名，测试入口直接启动探针 Activity。测试副本在基线的 162 个插件文件中仅更改了两处正式 Kotlin 文件，另加探针。不申请许可、不读取像素、不播放媒体、不修改系统设置。两次运行后均确认临时包移除。本次能证明挂载决策有误，不能据此推断发生了受保护画面泄漏。

## 处理逻辑

原逻辑在创建 SurfaceView 时设置安全标志，随后直接把 holder 交给输出端。Android 的非安全虚拟显示器可能将安全内容置空。显示器的安全输出和受保护缓冲合成标志还可能在外接协商完成后才同时出现。[Android Display](https://developer.android.com/reference/android/view/Display#getFlags())、[虚拟显示器安全标志](https://developer.android.com/reference/android/hardware/display/DisplayManager#VIRTUAL_DISPLAY_FLAG_SECURE)

- [视图工厂](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlProtectedViewFactory.kt)读取视图所在的显示器。仅在显示器有效且同时具备 `FLAG_SECURE` 与 `FLAG_SUPPORTS_PROTECTED_BUFFERS` 时提交挂载。holder 生命周期内监听显示变化，销毁或释放时注销。
- [注册表](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlProtectedViewRegistry.kt)沿用原有五秒回执期限。协商完成前保持遮挡，超时只作废本次视图，迟到的信号不能补挂。已经确认挂载后若失去保护，立即遮挡、同步分离并报告保护不足。恢复能力后须重新申请，旧视图不自动重挂。
- [五个新增 JVM 测试](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlProtectedDisplayTest.kt)全部通过。覆盖单一标志不足和协商后撤销、超时迟到、挂载中丢失保护、同编号视图替换、后台撤屏再恢复。标志变化由测试注入，真机副屏只覆盖持续缺少两个标志。

## 剩余六组可模拟的范围

| 组 | 可用替代手段 | 完成整组还需 |
| --- | --- | --- |
| CAP-DRM | 本轮私有虚拟副屏与保护撤销事件 | 真实外接链路上的授权播放和输出保护证据 |
| REG-VIEW | 视图重建、拒绝、旧帧隔离与重新挂载 | 实际外接输出重建后的画面、几何、颜色与受保护 HDR 字幕 |
| CAP-SUB | 自制时间标记、字幕排版和切换时钟 | 受保护 HDR 字幕合成与物理同步证据。此前[内屏 SDR](2026-12-29-android-pixel-tracks.md)结论限原场景 |
| REG-OS | [API 24 模拟器](evidence/2026-12-02-android-api24-arm64/receipt.json)可验证拒绝路径 | 有合格 AVC 解码器的 Android 7.0 真机上九项正向视频用例 |
| CAP-DV-MAP | 合成元数据与边界算术 | 独立目标参考帧、误差容限和有效映射对照 |
| CAP-DV-OUT | 注入能力变化和断接事件 | 指定的 Dolby Vision 解码、传输和显示链路，实际信号与画质对照 |

原候选 Android 为 27/33。本次变更正式源码，已有声明仍绑定原候选，没有将分项证据计作整组通过，也未改动发布门槛。
