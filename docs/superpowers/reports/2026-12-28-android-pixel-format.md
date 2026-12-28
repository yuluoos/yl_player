# Android CAP-FORMAT · Pixel 6 Pro 多格式播放和切轨

2026-12-28 · Android 16 / API 36 · arm64 Release · 提交 `ee26bd04` · 产品清单 `9bc29e36`

**Android CAP-FORMAT 整组通过。** 对照 [REQ-10](../specs/2026-09-20-playback-expansion-requirements.md) 和[格式目录](../../../tool/media_matrix/cases.json)，复核小米电视与 OPPO 既有记录，补入 Pixel 的 13 条静音用例和一条蓝牙双音轨用例。后者分三次观察实际出声、屏幕颜色和音调顺序。16 次运行使用同一 APK，按 14 个场景计数。没有改动产品代码。

[验收声明](evidence/2026-12-28-android-pixel-format/android-cap-format.json)绑定产品和需求摘要。产品清单匹配时 Android 通过 24/33，剩 9 组。全库通过 57/102，仍未达到发布条件。

## 真机结果

[预定判据](evidence/2026-12-28-android-pixel-format/gate.json) · [输入分析](evidence/2026-12-28-android-pixel-format/media.json) · [逐次事件](evidence/2026-12-28-android-pixel-format/observations.json) · [离线汇总](evidence/2026-12-28-android-pixel-format/results.json)

每个样片分别通过文件和手机内的受管 HTTP 回环服务加载，独立进程启动，选中音轨后检查开始画面。每次暂停定位到 2250、1250、0 毫秒，核对暂停状态、位置和目标颜色。恢复后检查片尾画面及同一会话自然结束。双轨样片在第一次定位前切到第二轨，第一次定位后切回，逐次确认选轨保持。

| 输入 | 文件 | HTTP | 设备视频解码器 |
| --- | --- | --- | --- |
| MKV HEVC Main 10 / AAC | 通过 | 通过 | c2.exynos.hevc.decoder |
| WebM VP9 Profile 0 / Vorbis | 通过 | 通过 | c2.exynos.vp9.decoder |
| MKV H.264 / AC-3 5.1(side) | 通过 | 通过 | c2.exynos.h264.decoder |
| MKV H.264 / DTS | 通过 | 通过 | c2.exynos.h264.decoder |
| MKV H.264 / AAC、Opus | 通过 | 通过 | c2.exynos.h264.decoder |
| MKV H.264 / AAC、Vorbis | 通过 | 通过 | c2.exynos.h264.decoder |

36 次暂停定位中，取到正确颜色时报告的位置均与请求值一致。播放器进入目标位置和暂停状态后，PixelCopy 最长等待 96 毫秒，门槛 1500 毫秒。该值只计算等待目标画面的阶段。两条 DTS 用例的欠载计数均缺失，其余 11 条返回 0。AC-3 5.1 是输入声道布局，本次未验证六路扬声器输出。

另用[自制样片](evidence/2026-12-28-android-pixel-format/make_fixture.sh)验证 16 秒 HTTP 连播。实际选轨在媒体位置 4290、8052、12119 毫秒切换，四段画面、轨道标识均与参考一致，结束位置 16028 毫秒。两条音轨独立解码后，取各段第 3 秒的波形，正向过零次数与目标频率偏差不超过 1。手机媒体路由采样为内置扬声器，应用音量为零。输入波形、选轨回调和视频表面像素无法证明实际出声或面板显示。

## 现场输出

手机连接已配对的蓝牙耳机，由现场人员设置媒体音量。经确认后用本地文件播放，应用音量 0.25。每段前 1.2 秒静音，随后有约 2.5 秒提示音。每次只询问实际观察结果，未提示目标顺序。三次播放都自然结束，均报告零音频欠载。

| 观察目标 | 三次换轨的媒体位置（毫秒） | 现场结果 |
| --- | --- | --- |
| 初次外部输出 | 4197、8202、12230 | 耳机声音正常，未留意画面。14 次系统媒体路由采样均为 A2DP。 |
| [补看屏幕](evidence/2026-12-28-android-pixel-format/visual.json) | 4096、8112、12157 | 红、蓝、绿、白。未记清音调，保留为缺测。 |
| [单独听音](evidence/2026-12-28-android-pixel-format/pitch.json) | 4206、8242、12275 | 低、高、低、高，与 AAC 425 Hz 和 Opus 1100 Hz 交替一致。 |

[现场分次反馈](evidence/2026-12-28-android-pixel-format/observer.json)与各次实际选轨、目标画面和输入频率分别核对。后两次只在启动前确认蓝牙输出，未重复采集路由。补听前重新安装了相同摘要的 APK，最终已卸载并确认包名不存在。未改变蓝牙、系统音量或温控设置，未录音录像。以上只验证实际可见、可听和切轨功能，未测量声学频率、面板光学延迟或端到端同步误差，也不代表扬声器实听、多声道直通、DRM 或 HDR 输出通过。

## 历史覆盖与源码复核

- [小米电视完整矩阵](2026-11-22-android-mitv-format-recovery.md)保留 40 条必测路径、两条不支持解码和两条截断容器错误。[OPPO 文件及 HTTP](2026-12-24-android-six-groups.md)覆盖 40 条路径，包括限定范围的无索引短片。[电视暂停定位](2026-12-25-android-mitv-format.md)记录 20 条路径和失败后的同包补验。
- [OPPO 长播音频路由](2026-12-22-android-route-soak.md)已核对播放中的 AudioTrack 在 A2DP 和扬声器间往返。[AV1 连续拼接](2026-12-24-android-av1-joins.md)仍由 [CAP-DECODE 声明](evidence/2026-12-28-android-pixel-decode/android-cap-decode.json)直接按摘要校验。以上场景未重跑。
- [目录交叉校验](evidence/2026-12-28-android-pixel-format/matrix.py)按输入 SHA-256、文件与 HTTP 分行，核对电视原始结论、OPPO 的 40 条最终结论、电视同包暂停补验和已通过的路由记录。保留历史失败及各次构建身份。
- 复核范围限于目录中 20 个必支持输入和附加音轨组合。无索引 MKV 仍限原报告的短片条件。自 `51b59e99` 后短片提取器未再修改。电视暂停预览沿用 `f8437d92` 与[软解及输出重建](2026-12-26-android-mitv-software-preview.md)的记录，后续[片尾修正](2026-12-28-android-oppo-refill-tail.md)覆盖软件定位。自 `6ffb04e5` 至冻结版本，Android 原生修改集中在 HLS、DASH 选档与加载策略，未改格式目录、渐进提取器或 FFmpeg 库。当前 Pixel 包另覆盖两条传输路径及硬解选轨。各设备的原始记录只适用于所列样片、固件与输出方式。

## 复核方法

[构建清单](evidence/2026-12-28-android-pixel-format/builds.json)记录 APK、DEX、动态库、样片、观测及探针摘要。Android 插件的 160 个产品文件逐一匹配冻结清单。六个既有样片的包内字节与基线仓库一致，其中两条双轨样片为额外输入。独立示例宿主使用 [ProfileActivity](../../../tool/decoder_probe/android_budget/ProfileActivity.kt.template) 的 PixelCopy 通道，包名改为 `dev.ylplayer.acceptance.pixelformat`，将示例的 `integration_test/support/range_media_server.dart` 复制到 `lib`，以[探针](evidence/2026-12-28-android-pixel-format/format.dart.template)为入口。第七个样片由同目录脚本生成到 `assets/test_media/format_matrix/output.mkv`。仅保存当前测试进程的事件和媒体路由类型。

以下命令只读归档，不连接设备。若保留了 APK 的七个输入，可另执行 `python3 -B reference.py <format_matrix 目录>` 复核文件、视频颜色和音轨。

```sh
cd docs/superpowers/reports/evidence/2026-12-28-android-pixel-format
shasum -a 256 builds.json results.json
python3 -B verify.py
python3 -B matrix.py
```

- `builds.json` SHA-256 `b310d1dca167ed011c96a44c2041459ea48319ece372c66336f532942f3e8d36`
- `results.json` SHA-256 `a147536a4bda99c11e8c7b6904e2e33e430a643bc1696a1296ea002fed3945fb`
