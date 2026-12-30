# Android CAP-SUB 受保护 HDR 字幕和整组复核

2026-12-30 · Pixel 6 Pro · Android 16 / API 36 · arm64 Release · 候选源码 `38babaf8`

**按系统实际呈现和现场观察验收，Android CAP-SUB 在已约定的格式与输出范围内通过。** 本轮新增的是 Widevine 保护的 BT.2020 PQ 视频与外置明文字幕。面板光学延迟单列未测，未读取受保护画面、未做亮度仪或色度计测量。内屏证据不覆盖外接显示、HDCP 或 Dolby Vision。

## 本轮结果

[最终版](evidence/2026-12-30-android-pixel-securepq/watch.json.gz)播放自制无声条纹视频。以本片一帧 40 ms 为本轮绝对偏差上限，逐次核对。负值代表字幕先出现。画面内文字按 Flutter 的实际排版内容和边界核对，现场反馈独立记录。

| 媒体时点 | 字幕状态 | 窗口呈现减去视频帧呈现 |
| --- | --- | ---: |
| 3 秒 | 月亮 | −16.636 ms |
| 7 秒 | 小船 | 0 ms |
| 11 秒 | 森林 | 0 ms |
| 15 秒 | 无文字 | 0 ms |

- 三组文字均位于视频矩形内。隐藏后渲染计数增长至 459，播放位置达到 18.262 秒。无播放错误，停止后会话和受保护输出已清空。
- [现场反馈](evidence/2026-12-30-android-pixel-securepq/observer.json)确认白色字幕、亮度合适、位于画面内、未见旧字残留，字幕消失后背景仍在变化。文字顺序由程序核对。
- 应用报告硬件解码器 `c2.exynos.hevc.decoder.secure` 和已提交的受保护视图。原生计数显示加密格式与 PQ，系统合成记录含 `BT2020_ITU_PQ`。保留的 Flutter 纹理编号是播放器资源，视图在受保护分支使用安全 SurfaceView 与单独的字幕层。
- 按 25 fps 的 PTS 确定每个边界视频帧，使用 Media3 纳秒目标与系统视频层请求时间完全相等的记录。只取该帧前后 400 ms 内唯一的应用窗口呈现记录，另核对换句事件和实际排版。未找到对应记录的点保持缺失。各次记录独立，不能外推最大延迟。

## 定位与复测

原控制器只给普通原生表面预留字幕合成时间。受保护分支通常到达字幕起点才通知 Flutter。首句还包含首次构建和独立窗口合成开销。首轮实际测得首句晚 149.558 ms。单靠媒体位置无法发现这个问题。

| 版本和目的 | 依次测得的系统显示偏差，单位 ms |
| --- | --- |
| timing，旧版基线 | +149.558、+58.342、+50.001、+83.425、+83.088、+83.330、缺失 |
| lead，受保护表面预留 60 ms | +66.650、缺失、−8.368、+16.659、+16.653、+16.711、+16.684 |
| cold，仅补测首次出现与第一次换句，首句另预留 50 ms | +49.962、0 |
| opening 和 onset，首句改为另预留 67 ms | 两次短测的窗口记录都未覆盖首句，未判通过 |
| watch，同一最终包的完整现场观察 | −16.636、0、0、0 |

前两次序列边界为 3.0、4.2、5.4、6.6、7.8、9.0、10.2 秒。第三次只测前两点。最终版完整现场观察另用较长句，包含仍待确认的首句，未拼接不同版本的数据。此前新包名返回 `drm.provisioning_required`，恢复此前获准测试的应用身份后可以使用系统已有预配。早期采集曾遗漏窗口时间和脚本启动失败，未用作通过证据。

[控制器](../../../packages/yl_player/lib/src/player_controller.dart)通过可选接口为匹配当前会话、已授权叠加且有安全 HEVC 解码器证据的 Android 输出读取合成余量。未选轨、首帧前、暂停、缓冲不足、非默认更新间隔或已调整倍速时不启用该补偿。基础余量上限 60 ms。首次出现前的额外余量只适用于完整文档的单条普通文字，至少持续 250 ms，查询最多推进到该句起点。首次预留不会再叠加到清除时间或下一句。播放时钟和用户偏移保持原值。设备覆盖仅限本轮 Pixel，其他同名解码器设备仍可能有不同的合成开销。

两条新增 [Dart 单测](../../../packages/yl_player/test/android_subtitle_timing_test.dart)验证首次预留、后续间隔、重叠提示、缓冲、暂停、会话隔离和上限，定向静态分析通过。

## 验收边界与材料

1. 沿用 [P02](2026-09-26-remaining-02-tracks-subtitles.md)、[电视轨道和字幕](2026-11-22-android-mitv-track-and-subtitle.md)、[DASH 字幕恢复](2026-12-20-dash-subtitle-recovery.md)以及台账中 OPPO、电视的图像和操作记录。覆盖约定的 SRT、WebVTT、TTML、ASS、SSA、PGS、VobSub 子集及已支持的内嵌和外挂组合。字体、样式、动画与位图的参考证据保持原范围。未扩展到任意容器组合、完整 libass 或加密内嵌字幕发现。
2. 沿用 [受保护 SDR 切轨与字幕](2026-12-29-android-pixel-tracks.md)、[明文 HDR 画面重建](2026-12-29-android-pixel-pqsub.md)及[刷新率切换](2026-12-30-android-pixel-cadence.md)。本轮没有重跑这些场景。受保护外接链路仍由 CAP-DRM 与 REG-VIEW 跟踪。
3. 以[既有样片生成器](evidence/2026-12-29-android-pixel-pqsub/sample.py)生成 HEVC Main 10，使用 [Shaka Packager v3.9.3](https://github.com/shaka-project/shaka-packager/releases/tag/v3.9.3) 和[官方 Widevine 测试配置](https://shaka-project.github.io/shaka-packager/html/tutorials/widevine.html)本地封装 CENC DASH，明文前导为零。仅回环提供样片和清单。授权的 USB 转发只转发加密连接，手机验证 Google 证书。未重新预配，未保存请求体、密钥、许可或画面。测试包和映射均已移除。
4. [构建清单](evidence/2026-12-30-android-pixel-securepq/builds.json)记录测试包与样片摘要。最终测试副本在 191 个 Android 插件及 Dart 文件中仅含[测试连接改动](evidence/2026-12-30-android-pixel-securepq/transport.diff)与[时间计数](evidence/2026-12-30-android-pixel-securepq/timing.diff)。[测试入口](evidence/2026-12-30-android-pixel-securepq/secure.dart.template)及[采集脚本](evidence/2026-12-30-android-pixel-securepq/probe.py)对应最终版。旧版至 opening 的图层查询间隔约 320 ms，onset 与 watch 缩短至 120 ms。
5. [源码复核](evidence/2026-12-30-android-pixel-securepq/source-review.json)逐项核查前一候选的 60 份通过记录，Android 与共享层变更涉及 28 个产品文件。保留原候选的 Apple 实现，排除并行开发中的 Apple 改动。使用未修改的发布检查器验证隔离候选，实际工作区仍独立检查源码一致性。

离线复算命令

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-30-android-pixel-securepq/verify.py
python3 -B docs/superpowers/reports/evidence/2026-12-30-android-pixel-securepq/inventory.py
```
