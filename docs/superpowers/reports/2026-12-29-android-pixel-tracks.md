# Android Widevine 受保护切轨与字幕叠加

2026-12-29 · Pixel 6 Pro · Android 16 · arm64 Release · 内屏 SDR · 基于 `188a56d4`

本轮通过受保护视频双向切轨、恢复自动选档、外置 WebVTT 和 SRT 字幕叠加与触控检查。没有更改播放器产品代码。CAP-DRM 仍需物理外接输出保护验证。CAP-SUB 的受保护 HDR 合成和物理同步仍待验收。

## 样片与保护边界

从[已有官方测试源清单](evidence/2026-12-28-android-pixel-widevine/plan.json)中的 CENC Tears 取两条 AVC 视频轨，各保留前五个完整的 12 秒分片。第二轨取原清单相对路径 `tears_h264_main_480p_2000.mp4` 的前 24000000 字节。按 sidx 核对长度后截取，移除音频和其他档位，未更改加密样本、初始化段或保护描述。两轨 tenc 的密钥标识不同，只有较低档与清单声明的默认标识相同。仅保存比较结果。清单与视频由本机回环提供，Google 官方许可沿用 USB 加密转发和手机系统 TLS 校验。未重新预配设备，未采集受保护像素、许可请求、响应或原始日志。

两次独立启动均只有一次成功许可交换。各自的播放会话编号保持不变，持续使用 `c2.exynos.h264.decoder.secure`，带渲染计数的采样均有 DRM 格式。停止后清空会话和受保护视图。两次均已卸载临时包并清理转发。

采样中的 `texture` 表示[控制器创建时分配的纹理 ID](../../../packages/yl_player_android/lib/src/android_player.dart)仍存在。实际绘制由 [YlPlayerView](../../../packages/yl_player/lib/src/player_view.dart) 优先选择受保护视图，[原生输出](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlProtectedViewFactory.kt)在挂载前设置安全标志。字幕由独立 Flutter 图层合成。物理面板上的每一帧和外接保护等级不在这组计数的证明范围内。

## 视频切轨与字幕时钟

[自动流程](evidence/2026-12-29-android-pixel-tracks/auto.json)使用公开会话命令，检查选中轨、固定档、视频几何、Media3 视频格式、渲染计数和字幕布局。表中帧数是该次播放的累计值。

| 阶段 | 采样位置 | 视频宽度 | 累计渲染帧 |
| --- | ---: | ---: | ---: |
| 初始自动 | 1096 ms | 320 | 28 |
| 固定高档 | 2506 ms | 854 | 64 |
| 固定低档 | 3895 ms | 320 | 99 |
| 恢复自动后定位并继续 | 27626 ms | 854 | 144 |

两次固定档均有多次就绪状态下持续出帧的采样。1258 ms 有一次 Media3 缓冲采样，计数为 32 帧，1499 ms 已就绪且计数为 40 帧。定位到 26 秒时也采到缓冲状态。这里确认切轨成功，未认定全程零缓冲。没有音轨切换或加密内嵌字幕播放结论。

- 固定两档及恢复自动期间，外置 WebVTT 保持显示在画面内。尝试发现受保护内嵌字幕时按约定拒绝，原字幕仍在，视频继续可控。
- 4026 ms 暂停并切换到 SRT，位置不变。定位到 26 秒后显示第二条。在暂停状态增加 5 秒偏移后显示第一条，清零后恢复第二条。关闭后布局与字幕列表均清空，继续播放后仍为空。

## 内屏观察与触控

[现场流程](evidence/2026-12-29-android-pixel-tracks/watch.json)不执行固定选档。播放时字幕布局依次显示两个 WebVTT 提示和一个 SRT 提示，再关闭字幕。自动核对了应用生成的文字和实际排版内容，所有非空字幕框均在视频区域内。字幕位置的四次按下均到达上层监听器。19.253 秒关闭字幕，21.265 秒仍在播放，原生渲染计数继续增长。

[现场反馈](evidence/2026-12-29-android-pixel-tracks/observer.json)确认字幕清楚、位于视频内、没有观察到旧字残留，隐藏后视频继续。观察者未记住文字和数字顺序，不能据此声称逐字人工比对通过。触控证据限于测试应用收到事件。

## 离线复核

[测试入口](evidence/2026-12-29-android-pixel-tracks/tracks.dart.template) · [样片及采样脚本](evidence/2026-12-29-android-pixel-tracks/observe.py) · [临时计数差异](evidence/2026-12-29-android-pixel-tracks/trace.diff) · [构建摘要](evidence/2026-12-29-android-pixel-tracks/builds.json)

核对 Android 插件 161 个文件和播放器 Dart 库 59 个文件。候选仍为 `79633afb`。仅测试副本增加原生计数日志并使用已记录的许可转发。独立测试宿主直接观察内部字幕列表，Dart 分析提示两处跨包内部成员使用及导入、弃用信息，Release 构建成功。构建摘要 SHA-256 为 `9b944c71444368dc8da5f1e4128b3781abfd814a55fc91d9c562ab744468d15e`。

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-29-android-pixel-tracks/verify.py
```
