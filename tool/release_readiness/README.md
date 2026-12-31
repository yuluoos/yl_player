# Release readiness inventory

P08-D 的离线汇总入口。当前需求基线的全部 33 个 CAP/ERR/REG 组分别登记
Android、iOS、macOS，共99行；另有性能目标、消费者、远程CI三个必要门槛。
这是组级索引，具体格式/脚本/链路子行仍由 P01–P07 报告维护。它不会执行构建、
联网、播放、设备发现、模拟器、GPU或性能采样。

```sh
# 0 = 台账结构/证据有效；输出仍可能 releaseReady=false。
python3 -B tool/release_readiness/check.py
# 0 = 所有组的完整验收声明有效且源码匹配；1 = 仍有缺口；2 = 输入/证据无效。
python3 -B tool/release_readiness/check.py --require-ready
# 测试已进入 check_foundation.sh 的既有 playback_benchmark 发现入口。
python3 -B -m unittest discover -s tool/playback_benchmark -p test_release_readiness.py
```

## 2026-12-31 Android 发布候选复核

[源码复核和增量回归](../../docs/superpowers/reports/2026-12-31-android-candidate.md)
将候选 `8c26a68f` 与 29 组 Android 历史记录逐项核对，4 组仍缺外部条件。
以下命令只校验此次复核，原始三端发布台账和严格发布检查保持不变。

```sh
python3 -B tool/release_readiness/android_candidate.py
python3 -B -m unittest tool.release_readiness.test_android_candidate
```

## 2026-12-30 Android REG-VIEW 系统副屏验收

[Pixel 6 Pro 独立副屏重建](../../docs/superpowers/reports/2026-12-30-android-pixel-screenview.md)
补齐普通视频副屏输出。结合既有内屏受保护 HDR 和不安全副屏拒绝挂载记录，
按系统副屏范围通过。**物理外接重建单列未测**，HDCP 与 Dolby Vision 仍需真实链路。

沿用候选 `38babaf8`，Android 29/33，整体 62/102。Android 余下 CAP-DRM、
CAP-DV-MAP、CAP-DV-OUT 和 REG-OS。整仓源码匹配与其他发布门槛仍须单独通过。

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-30-android-pixel-screenview/inventory.py --isolated
```

## 2026-12-30 Android CAP-SUB 受保护 HDR 字幕验收

[Pixel 6 Pro 系统呈现和现场观察](../../docs/superpowers/reports/2026-12-30-android-pixel-securepq.md)
补齐已约定字幕范围的最后一项。首句提前 16.636 ms，两次换句和清除均同次刷新。
光学延迟另列未测。受保护输出的可选合成时间提示不改变播放进度、用户偏移或安全表面。
旧适配器无需实现新增接口，继续用原有时钟。

候选 `38babaf8` 保留前一版 Apple 实现，复核了 28 个变化文件与 60 份既有通过记录。
隔离候选通过 61/102，其中 Android 28/33。余下 CAP-DRM、CAP-DV-MAP、CAP-DV-OUT、
REG-OS、REG-VIEW 仍缺外部条件。实际工作区源码摘要不同仍会阻塞发布。

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-30-android-pixel-securepq/inventory.py
```

## 2026-12-29 Android CAP-LIVE 系统显示验收

[Pixel 6 Pro 直播延迟](../../docs/superpowers/reports/2026-12-29-android-livelatency.md)
按本轮确认的源到系统显示口径通过。三协议两模式共 12 场有效断流对照和 6 场显示测量。
面板发光延迟单列为未测。候选源码 `210f3b8f` 保持不变，Android 通过 27/33，
剩余 6 组缺外部条件。全库候选通过 60/102，16 项未完成整组验收，26 项缺外部条件。
工作区产品源码不匹配时，原检查器仍阻塞已有通过项。

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-29-android-livelatency/inventory.py --isolated
```

## 2026-12-29 Android REG-DIAG 整组验收

[Pixel 6 Pro 诊断与日志验收](../../docs/superpowers/reports/2026-12-29-android-regdiag.md)
复核 ERR-01 至 ERR-12，新增许可 502、HLS 分片 504 重试与无效清单记录。
Media3 日志改用进程共享的固定标记，接入影响见
[Android 说明](../../packages/yl_player_android/README.md#android-diagnostics-and-media3-logging)。
清单格式错误只请求一次并报告 `source.invalid`。

候选源码摘要 `210f3b8f` 对应 `a523b40a` 加本轮 Android 变更。
Android 通过 26/33，CAP-LIVE 尚未完成整组验收，另 6 组缺外部条件。
全库候选通过 59/102，17 项未完成整组验收，26 项缺外部条件。
实际工作区产品源码不同仍会按 `source_changed` 阻塞已有通过项。

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-29-android-regdiag/verify.py --isolated
```

## 2026-12-29 Android ERR-07 许可错误整组验收

[Pixel 6 Pro 许可错误验收](../../docs/superpowers/reports/2026-12-29-android-err07-unified.md)
复用拒绝、明确过期、续期及跨密钥超时记录，只补测回环许可服务返回 410 和 503。
两者均报告普通许可失败。共享 Dart 提示补充了超时后的排查建议。

候选源码摘要 `5d5605b7` 对应提交 `8a8a5b61` 加上述提示修改。
Android 通过 25/33，CAP-LIVE 和 REG-DIAG 尚未完成整组验收，另 6 组缺外部条件。
全库候选通过 58/102，18 项未完成整组验收，26 项缺外部条件。
工作区产品源码与候选不一致时，检查器仍按 `source_changed` 阻塞已有通过项。
可离线还原候选并复核原有 57 份声明和新增的 ERR-07 声明。

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-29-android-err07-unified/verify.py --isolated
```

## 2026-12-29 Android Widevine 受保护切轨与字幕

[Pixel 6 Pro 内屏验收](../../docs/superpowers/reports/2026-12-29-android-pixel-tracks.md)
通过双向受保护视频切轨、恢复自动选档、外置 WebVTT 和 SRT 切换、定位、偏移、隐藏和触控。
现场确认文字清楚、无可见残留，隐藏后视频继续。文字顺序由程序核对。
CAP-DRM 仍需外接保护证据。CAP-SUB 仍需受保护 HDR 合成与物理同步证据。

## 2026-12-29 Android Widevine 双保护描述与轮换

[Pixel 6 Pro 真机记录](../../docs/superpowers/reports/2026-12-29-android-pixel-entitlement.md)
覆盖双 PSSH 视频的 5 个密钥变化点。针对 17.915 秒的缓冲，最终版本只复测片尾 9 秒，
最后一次许可等待 3.101 秒，渲染 216 帧，起播后未采到再缓冲。
受保护视频切轨与 SDR 字幕的后续结果见上方记录。

## 2026-12-29 Android Widevine 日志与跨密钥错误

[Pixel 6 Pro 真机记录](../../docs/superpowers/reports/2026-12-29-android-pixel-rotation.md)
确认跨密钥超时的原生诊断、失败事件和状态编号一致。修复两端桥接对象字符串泄漏风险。
7497 行测试进程日志未命中受测敏感特征，Media3 仍输出异常栈。当时未通过的双保护描述样片见上方后续复测。

## 2026-12-29 Android Widevine 停止清理

[Pixel 6 Pro 停止对照](../../docs/superpowers/reports/2026-12-29-android-pixel-renewal-faults.md#停止时的-sessionstale-复核)
确认修复后组件仍正常销毁，原生登记释放一次，迟到解绑和 `session.stale` 均从 1 次降至 0 次。
REG-DIAG 的完整脱敏和轮换错误关联仍待验收。

## 2026-12-29 Android Widevine DASH 跨段等待

[Pixel 6 Pro 双段复测](../../docs/superpowers/reports/2026-12-29-android-pixel-period-lookahead.md)
确认下一段密钥在接管前 1697 ms 就绪，播放至 45.427 秒，起播后再缓冲 0 次。
真实轮换、受保护切轨、外接保护和字幕仍待验收。台账移除未引用的 AV1 网络 CPU 报告索引，
原报告及其摘要仍由 CAP-DECODE 声明直接核验。

## 2026-12-29 Android 跨段续期与真实拒绝

[Pixel 真机记录](../../docs/superpowers/reports/2026-12-29-android-pixel-renewal-faults.md)
确认后台返回、Shaka 官方 401 和受控续期断网。修复停滞握手未收尾及跨段共享会话导致的播放终止。
原 12 秒分界样例已播放至 44.542 秒，跨段仍有一次缓冲采样。真实轮换和输出保护尚待验收。
台账索引移除重复的 AV1 BT.709 报告条目，该报告仍由 CAP-DECODE 声明直接核验。

## 2026-12-29 Android Widevine 设备预配与续期

[Pixel 6 Pro 真机记录](../../docs/superpowers/reports/2026-12-29-android-pixel-provision.md)
确认设备预配、CENC 和 CBCS 受保护播放、定位及官方短期许可到期。修复续期时的停滞，
20 秒许可持续播放到 45.648 秒。直连超时，成功用例借助 USB 转发加密连接。
提供方拒绝、轮换、物理保护和完整日志脱敏仍待验收。Android 冻结台账仍有 9 组开放。

## 2026-12-28 Android 公开 Widevine 样片与直播直接取帧

[Widevine 真机复测](../../docs/superpowers/reports/2026-12-28-android-pixel-widevine.md)
修复受保护清单被拒绝和可选隧道探测误判。CENC、CBCS 均已读到视频数据，设备还需预配。
[三协议直播取帧](../../docs/superpowers/reports/2026-12-28-android-pixel-liveclock.md)
记录了源到视频表面的画面年龄和暂停交付后的等待。物理光学延迟和发布目标仍待验收。

冻结清单 `9bc29e36` 下 Android 仍有 9 组开放。本轮 Android 候选 `18cba1a7` 改动 3 个产品文件，
未迁移已有 57 份通过声明。旧索引中的 [DASH 超时](../../docs/superpowers/reports/2026-12-21-android-dash-timeout.md)
与[直播追赶](../../docs/superpowers/reports/2026-12-21-android-live-catch-up.md)继续由 Android CAP-DASH 声明按摘要校验。

## 2026-12-28 Android 多格式播放

[Pixel 6 Pro 真机与历史矩阵复核](../../docs/superpowers/reports/2026-12-28-android-pixel-format.md)
完成 Android CAP-FORMAT。13 条新增静音用例和双音轨现场观察通过。屏幕颜色和蓝牙耳机音调
分次核对。OPPO、小米电视既有格式矩阵和路由记录按原始文件复核。AV1 拼接报告继续由
CAP-DECODE 声明直接校验。

冻结产品清单 `9bc29e36` 匹配时 Android 通过 24/33，剩 2 组缺整组验收、7 组缺外部条件。
全库通过 57/102，仍有 18 组缺整组验收、27 组缺外部条件。

## 2026-12-28 Android 解码策略

[Pixel 真机与现有解码准入复核](../../docs/superpowers/reports/2026-12-28-android-pixel-decode.md)
完成 Android CAP-DECODE。正式软解范围仍限已测 OPPO 配置。Pixel 强制硬解切源与
定位通过，未获准的配置在硬解不可用时明确拒绝。独立实验的 Pixel 软解十分钟只完成
126 次回跳，未达到 140 次，未开放。旧版 OPPO 预算原始记录由新声明按摘要直接校验。

产品清单仍为 `9bc29e36`。匹配时 Android 通过 23/33，剩 3 组缺整组验收、7 组缺外部条件。
全库通过 56/102，仍有 19 组缺整组验收、27 组缺外部条件。下方迁移记录对应
`43e7b53d` 的历史台账，逐行对比脚本在该提交上运行。

## 2026-12-28 统一发布源码复核

[Android CAP-ABR 整组验收](../../docs/superpowers/reports/2026-12-28-android-abr-unified.md)
通过。提交 `6852b96c` 的 657 个产品文件与候选清单 `9bc29e36` 完全一致。
复核保留原 54 份声明的判据和文件引用，仅新增 Android CAP-ABR 一组通过。
匹配该清单时，Android 通过 22/33，仍有 4 组缺整组验收、7 组缺外部条件。
全库通过 55/102，另有 20 组缺整组验收、27 组缺外部条件，尚不能发布。
工作区产品源码偏离该清单时，全部 55 组仍按 `source_changed` 阻塞。

## 2026-12-26 发布复核

[小米电视限档音频交接](../../docs/superpowers/reports/2026-12-26-android-mitv-abr-audio.md)。只复测 HLS 和 DASH 两条仍失败的极弱网限档曲线。最终包两场重复音频合计从 188,196 字节降到 0。HLS 在设置和解除上限时保留了可播数据，画面延后切换，中途仍停 3 次。DASH 保留了后续段音频，当前段视频仍需重载，中途停 2 次。CAP-ABR 未通过。该组直接引用已满 20 份，[旧版 DASH 断网报告](../../docs/superpowers/reports/2026-12-22-android-dash-repeat.md)仍由 CAP-DASH 和 CAP-PERIOD 验收声明按摘要引用。

[小米电视极弱网起播预读](../../docs/superpowers/reports/2026-12-26-android-mitv-abr-reserve.md)。只复测四个失败场景。全自动 HLS、DASH 分别由 2、3 次停顿降到各 1 次，两场合计等待 10.897 → 5.043 秒。限档后两场中途仍各停 2 次，整场合计多等 113 毫秒，写出字节多 7.0%。CAP-ABR 仍阻止发布。该组已达 20 份直接引用上限，[荣耀 HLS 低延迟旧报告](../../docs/superpowers/reports/2026-12-21-android-hls-low-latency.md)仍由 CAP-DASH 验收声明按摘要引用。

[小米电视极弱网预读与自动降档](../../docs/superpowers/reports/2026-12-26-android-mitv-abr-drain.md)。在这台电视上，限档对照中的高低档请求不再重叠。全自动 HLS 停顿从 3 次减至 2 次，DASH 提前约 2.1 秒显示低档画面，仍停顿 3 次。两场总等待接近原版。CAP-ABR 继续阻止发布。台账改为直接引用本次报告，[荣耀 HLS 旧报告](../../docs/superpowers/reports/2026-12-21-android-hls-abr.md)仍由 CAP-DASH 验收声明按摘要引用。

[小米电视画质上限与真实网络交接](../../docs/superpowers/reports/2026-12-26-android-mitv-abr-handoff.md)。修复高档缺失尺寸时越过初始上限及误触发解码器回退的问题。五场真机复测均未再下载超限视频分片。HLS 有线转 Wi-Fi、DASH Wi-Fi 转有线均未新增再缓冲。CAP-ABR 仍需处理极弱网停顿并验证其他设备档位和自动选档振荡。台账用本次报告替换直接索引的荣耀 DASH 旧报告，后者仍由 CAP-DASH 等验收声明按摘要引用。

[小米电视脚本原件验收](../../docs/superpowers/reports/2026-12-26-android-mitv-original-scripts.md)完成 Android CAP-JS。9 份原件均与冻结哈希一致，受控解析、异常与取消、缺参与迟到响应、Media3 播放交接共 36 项通过。未访问真实频道。台账已达 1,000 个索引项，移除无行直接引用的旧索引 `android-err-01-hls-cycle-1221`，其文件和摘要仍由后续验收声明引用。

[小米电视公网 RTMPS 验收](../../docs/superpowers/reports/2026-12-26-android-mitv-public-rtmps.md)完成 Android CAP-RTMP。修复首次出画时切换隧道模式导致的重复拉流和黑屏。公网合成直播持续 61.053 秒，38 次扫描线采样均有变化，单读者停止后关闭。历史通过的场景未重跑。

独立验收快照 `a1078e89` 在原冻结清单 `54e7f14c` 上仅更新四个 Android 产品文件。102 行中有 54 行通过，21 行缺整组验证、27 行缺外部条件。Android 通过 21/33，剩余 12 组。该快照保留原 Apple 版本。当前工作区另有 Android、共享层和 Darwin 源码差异，跨平台检查仍显示 `source_changed`，当前有效通过数为 0。以下记录按各轮当时的条件保留。

[Android 剩余 14 组的验收条件与小米电视画质复测](../../docs/superpowers/reports/2026-12-26-android-mitv-ladder.md)。小米电视已验证 HLS 和 DASH 固定高档、画质上限，以及 DASH 跨段保留、缺档回退和回看。保留首次画面检查失败。后续的真实网络交接见本节开头。

[小米电视 HEVC HLS 从指定位置续播](../../docs/superpowers/reports/2026-12-26-android-mitv-hls-resume.md)。从 2.25 秒起播时，自动模式下重复传输从 41,693 字节降至 0，首次暂停前的再缓冲从 538 毫秒降至 0。三种缓冲模式和 AVC、零起点对照均完成四次暂停定位及片尾播放。

[小米电视 HLS 低延迟切换与长暂停恢复](../../docs/superpowers/reports/2026-12-26-android-mitv-livewait.md)。两场从切换指令到首次采到直播窗口内的播放位置分别用时 267 和 268 毫秒。切换和过期恢复各保留一次加载，回到窗口后、恢复播放后均无新增再缓冲。CAP-LIVE 仍需光学测量。

[小米电视 HEVC HLS 点播首段交接](../../docs/superpowers/reports/2026-12-26-android-mitv-gop.md)。三种模式各复测两轮，六场起播均保留红色开场，每场前四个资源的重复传输从 34,675 字节降至 0。首次暂停前再缓冲从 447–475 毫秒降至 0，起播仍需 1.29–1.95 秒。

[小米电视 HEVC 点播暂停定位](../../docs/superpowers/reports/2026-12-26-android-mitv-hlsseek.md)。三种缓冲模式下，HEVC 和 AVC 共 24 次暂停定位均首次取样命中。首次暂停后到片尾无新增缓冲。该轮保留的首段重复读取已在上方复测中解决。

[小米电视 HLS 低档起播](../../docs/superpowers/reports/2026-12-26-android-mitv-lowstart.md)。小米电视低延迟 HLS 点播在大码率跨度下，六秒内升档从 0/3 提升至 3/3。慢链路保持低档，常速弱网和倍速双断网均播完且无再缓冲。

[小米电视 HEVC 直播起播](../../docs/superpowers/reports/2026-12-26-android-mitv-hevc-live.md)。小米电视 HEVC 直播两组原版各复现两次起播重复传输。修复后两组重复媒体均为零，首个公开画面前的解码器准备耗时归入启动，四次长暂停恢复后均未再缓冲。

[小米电视默认 HTTP 直播与流畅点播](../../docs/superpowers/reports/2026-12-26-android-mitv-platform.md)。小米电视六组 HLS 冷启动从 0/6 通过提升到 6/6，首帧后再缓冲合计从 1,366 毫秒降至 0，重复媒体从 275,533 字节降至 0。两种直播入口的长暂停恢复和 1.25 倍速点播双断网回归通过。

[小米电视 HLS 点播起播](../../docs/superpowers/reports/2026-12-26-android-mitv-vod.md)。单档和双档在默认缓冲、低延迟和平台默认网络下共六场冷启动。相同探针下原版通过 1/6，修复版 6/6。修复后起播再缓冲和重复媒体传输均为零。常速弱网和 1.25 倍速双断网回归通过。

[小米电视 HLS 直播起播](../../docs/superpowers/reports/2026-12-26-android-mitv-start.md)。自动识别和显式 HLS 两次直播起播的重复传输均从 93,812 字节降到 0，再缓冲分别从 306 和 170 毫秒降到 0。 切换到低延迟和长暂停恢复通过。CAP-LIVE 仍需物理光学时延验收。

[小米电视 HLS 长暂停后恢复播放](../../docs/superpowers/reports/2026-12-26-android-mitv-resume.md)。自动识别、显式 HLS 和自动识别暂停满 60 秒三次低延迟复测分别用 207、179、234 毫秒恢复播放。三次均无重连，恢复后均未再缓冲。每次恢复前仍有一次加载，依次为 172、154、184 毫秒，已计入会话再缓冲。 CAP-LIVE 仍缺物理光学时延验收。

[小米电视 HLS 直播窗口过期后的低延迟追帧](../../docs/superpowers/reports/2026-12-26-android-mitv-live.md)。流畅播放切换到低延迟后，自动识别和显式指定 HLS 分别在 1004 和 502 毫秒首次采到窗口内播放，两次切换均未重连。当时第二次长暂停恢复仍发生窗口过期重试，后续结果见上文。

[小米电视多格式暂停定位](../../docs/superpowers/reports/2026-12-25-android-mitv-format.md)。最终包首轮 19/20，保留失败并用同一 APK 补测后，10 种样片的本地文件和 HTTP 回环共 20 个场景均通过。暂停时核对了 62 个目标画面，另有两次短暂播放后再暂停的检查通过。 仍缺其他设备和物理音视频输出证据。

[小米电视暂停定位与倍速双断网](../../docs/superpowers/reports/2026-12-25-android-mitv-seek.md)。最终包在 MiTV-MTTP0 上通过 8 个暂停定位场景，共检查 24 个目标画面。1.25 倍速下 HLS 和 DASH 各两轮双断网均恢复高档，未发生再缓冲或重复媒体传输。验收仍缺少其他设备、真实网络切换和物理音视频输出证据。

[小米电视 HLS 起播与 RTMP 长播复测](../../docs/superpowers/reports/2026-12-25-android-mitv-playback.md)在 MiTV-MTTP0 上验证了两次 HLS 常速起播，首批分片不再重复下载。RTMP 660 秒内两次断流都恢复，停止后活动连接归零。CAP-RTMP 仍需获准的外网 RTMPS 端点。倍速双断网结果和画面采样边界见报告，CAP-ABR 仍未通过。

[OPPO 最低档交付和重复下载复测](../../docs/superpowers/reports/2026-12-25-android-abr-delivery.md)记录起播预读、最低档回填及断网时的恢复判断。六场极弱网中，原版两次重复下载分别为 700,165 和 717,177 字节，最终版为 545,925 字节。两次原版累计等待分别为 44.676 和 33.364 秒，最终版为 33.731 秒。最终版仍有 10 次中途停顿，CAP-ABR 仍未通过。

[OPPO 多段 DASH 固定画质和极弱网复测](../../docs/superpowers/reports/2026-12-25-android-abr-cross.md)验证跨段提交低档选择、恢复自动后的画面和再缓冲。跨段固定低档通过。同轮六场整场等待合计 34.608 → 31.133 秒，中途停顿 8 → 9 次。在最终版七场限档回填中，7 场满足恢复后画面稳定检查，0 场升档后再降档，0 场同时通过零中途停顿和画面门槛。六场累计等待减少约 10%，但停顿次数增加。CAP-ABR 仍未通过。

[OPPO HLS 首片选档和极弱网回填](../../docs/superpowers/reports/2026-12-25-android-abr-resume.md)记录恢复后首片被扣除的处理。在新增 HLS 场景中，最终版恢复高档后保持到片尾。同轮六场极弱网对照，中途停顿合计 10 → 8 次，出现多次中途停顿的场次 4 → 2。整场等待合计 30.08 → 38.68 秒。其中 DASH 跨段固定低档失败的一场另列，时长合计使用补测结果。CAP-ABR 仍未通过。

[OPPO 累计等待和 DASH 跨段复测](../../docs/superpowers/reports/2026-12-25-android-abr-period.md)记录跨段轨道 ID 和顺序变化时的画质匹配，以及最低档恢复等待。六场极弱网累计等待从 44.43 秒降到 37.02 秒，仍有 11 次中途停顿，HLS 有两场再次降档。CAP-ABR 继续阻止发布。

[OPPO 分片交付和恢复后画质复测](../../docs/superpowers/reports/2026-12-25-android-abr-flow.md)记录最低档恢复后的预读、同一分片重复传输和再次限速时的画质变化。最终版在恢复后再次限速的两场中均保持高档，重复媒体字节合计下降 15.1%，但整场等待合计增加 9.7%。同一常速策略的反序补测仍有 DASH 跨段回落，CAP-ABR 保留阻塞。

[OPPO 极弱网耗尽复测](../../docs/superpowers/reports/2026-12-25-android-abr-drain.md)核对最低档播放中反复停顿和整场等待。常速托管点播在最低档曾达到正常预读目标后，下一次耗尽才逐步缩短额外等待。未攒满时保留原保护。报告列出两次断网前后的实际交付、停顿和未通过的连续性用例。

[OPPO 加严弱网复测](../../docs/superpowers/reports/2026-12-25-android-abr-recovery.md)覆盖常速托管点播降到最低档后的恢复。切档和后续耗尽分别设置等待上限，DASH 预读下一段时保留原计时。原加严配置两轮均通过低档连续性检查，更早限速时仍会停顿，报告另列切档开销和整场耗时。

[OPPO 最低画质连续断网复测](../../docs/superpowers/reports/2026-12-25-android-abr-refill.md)覆盖 HLS 和多 Period DASH。多档点播只选中最低档时，常速托管播放额外预读 5 秒以应对连续中断，仍遵守字节预算和显式缓冲限制。报告分别记录低档期间与手动切换时的停顿。

[OPPO 点播画质切换复测](../../docs/superpowers/reports/2026-12-25-android-abr-switch.md)覆盖托管 HLS 和多 Period DASH。单档和自动选档切换时，如果队列清空后能快速补足可播数据，播放器可提前恢复一次。弱网传输中断期间仍可能停顿。两组 1.25 倍速自动选档均无再缓冲。

[OPPO 运行时画质上限复测](../../docs/superpowers/reports/2026-12-25-android-abr-caps.md)修复自动选档时设置过低上限导致的 HLS 画面冻结和 DASH 会话失败。当前档位都无法满足新上限时，命令返回 `policy.unsupported`，保留原上限和播放会话。真实网络交接和其他设备档位仍待验证。

## 2026-12-24 发布复核

[OPPO AV1 拼接点复测](../../docs/superpowers/reports/2026-12-24-android-av1-joins.md)覆盖 1080p 和 720p 两份连续点播样片，每份 49 个拼接点。1080p 拼接点内超过 150 毫秒的视频提交间隔从 46 次降至 0 次，最长从 424 降至 102 毫秒。全片 18,000 帧与音频播放头的偏差均在 150 毫秒内。

[OPPO 六组真机验收](../../docs/superpowers/reports/2026-12-24-android-six-groups.md)覆盖 AV1 连续点播、文件和 HTTP 格式矩阵、弱网选轨、HLS 窗口恢复、RTMP 长播与非 DRM 诊断。
修复短 MKV 无索引定位时从头播放的问题，并减少高帧率 1080p AV1 网络点播的画面滞后。该轮发现的重复封装接缝问题已在上方复测中处理。

[OPPO AV1 拖到进度条终点](../../docs/superpowers/reports/2026-12-24-android-av1-seek-end.md)修复音轨略长于视频时拖到片尾仍显示旧画面的问题。
修复前 6 例复现。修复后通过 19 项按实际片长定位、12 项定位回归和 8 项播放对照。
3 个分辨率的末帧时间戳均与样片一致。其他设备与物理音画输出仍需验收。

产品源码清单 `376fe781` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。Android 仍有 14 组待完成。
[OPPO AV1 播放中定位到片尾](../../docs/superpowers/reports/2026-12-24-android-av1-playing-seek.md)修复结束时仍显示旧画面、无音轨视频进度超过片长的问题。
修复前 5 例复现。修复后通过 10 项播放中定位、11 项片尾暂停定位、6 项常规定位和 8 项播放对照。
3 个分辨率的末帧时间戳均与样片一致。其他设备与物理音画输出仍需验收。

产品源码清单 `6c378a34` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。Android 仍有 14 组待完成。
[OPPO AV1 片尾暂停定位](../../docs/superpowers/reports/2026-12-24-android-av1-last-frame.md)修复暂停时拖到最后一帧内仍停留在旧画面的问题。
修复前 4 例复现。修复后在当前设备上通过 11 项片尾定位、6 项常规定位和 8 项播放对照。
3 个分辨率的末帧时间戳均与样片一致。其他设备与物理音画输出仍需验收。

产品源码清单 `a1f3a713` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。Android 仍有 14 组待完成。
[OPPO AV1 暂停定位](../../docs/superpowers/reports/2026-12-24-android-av1-paused-seek.md)修复进度更新后仍停在旧画面的问题。
修复前 4 例复现。修复后在当前设备上通过 11 项定位用例与 8 项播放对照，覆盖首播前、
片尾返回、连续定位、原生视图重挂和托管 HTTP 回环。其他设备与物理音画输出仍需验收。

产品源码清单 `e0e8d675` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。Android 仍有 14 组待完成。
[OPPO 标清 AV1 BT.709 30 fps 长播](../../docs/superpowers/reports/2026-12-24-android-av1-sd30.md)在已核验的固件和解码模块上，
让 640×360 和 854×480 的 30/1 fps 限幅 BT.709 视频使用原生窗口。两档各通过 10 分钟
托管 HTTP 回环、反复定位和取色检查，应用 CPU 预算保持不变。Android 内部协议升至 9，需同步重建 Dart 和原生包。

产品源码清单 `da7d5743` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。Android 仍有 14 组待完成。
[OPPO 标清 AV1 BT.709](../../docs/superpowers/reports/2026-12-24-android-av1-bt709.md)在指定固件和解码模块上新增
640×360、854×480 的 24/1 fps 限幅 BT.709 组合。两档分别通过 10 分钟回环长播。
标清 BT.709 的 30/1 fps 候选包已修正颜色，持续播放仍超出 CPU 预算，继续拒绝。

产品源码清单 `f84426d1` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。Android 仍有 14 组待完成。
[OPPO 标清 AV1](../../docs/superpowers/reports/2026-12-24-android-av1-sd.md)在指定固件和解码模块上新增
640×360、854×480 的 30/1 fps 限幅 BT.601 组合。两档各通过 10 分钟回环长播。
标清 BT.709 取色超出容差，继续拒绝。仍需其他设备、固件和物理音画验证。

产品源码清单 `318a5b6c` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。Android 仍有 14 组待完成。
[OPPO 1080p AV1 网络长播](../../docs/superpowers/reports/2026-12-24-android-av1-network-cpu.md)复现并修复了第三次回跳附近的 CPU 超限。
保持原有 5 秒内 3000 毫秒 CPU 上限，托管与默认策略各通过 10 分钟回环长播。

## 2026-12-23 发布复核

产品源码清单 `4e2054b5` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。Android 仍有 14 组待完成。
[OPPO AV1 HTTP 续读](../../docs/superpowers/reports/2026-12-23-android-av1-http.md)修复了分段响应导致的起播和定位失败。
720p、1080p 的默认与托管短测均通过。1080p 内置回环服务长播仍触发 CPU 保护。

产品源码清单 `79152053` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。Android 仍有 14 组待完成。
[OPPO AV1 1080p 30000/1001](../../docs/superpowers/reports/2026-12-23-android-av1-cpu.md)复现并修复重复定位时的 CPU 超限。
在原有限额下，诊断版和最终版分别通过 10 分钟长播，最终版的 30/1 对照也通过。

产品源码清单 `5c3a48b1` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。Android 仍有 14 组待完成。
[OPPO AV1 720p 分数帧率复测](../../docs/superpowers/reports/2026-12-23-android-av1-720-fractional.md)记录了 24000/1001 和 30000/1001 两档的准入修复。
两档均通过逐帧、公开入口、回环 HTTP 定位和各 10 分钟长播。1080p 30000/1001 仍受限。

产品源码清单 `f8a6fa18` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。Android 仍有 14 组待完成。
[Android 托管网络倍速点播](../../docs/superpowers/reports/2026-12-23-android-managed-speed.md)复现了 1.25 倍速下 HLS 和 DASH 连续断网时的再缓冲。
修复后 OPPO 各两轮无再缓冲。CAP-ABR 仍待实际网络切换和其他设备档位验证。

产品源码清单 `b98c7996` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。Android 仍有 14 组待完成。
[Android 1.25 倍速连续断网](../../docs/superpowers/reports/2026-12-23-android-abr-speed.md)复现了 HLS 和 DASH 点播约 3.5 秒的停顿。
修复后 OPPO 各两轮无再缓冲。CAP-ABR 仍待实际网络切换和其他设备档位验证。

产品源码清单 `b6b75e53` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。Android 仍有 14 组待完成。
[Android 托管 HLS 长暂停后恢复播放](../../docs/superpowers/reports/2026-12-23-android-hls-expiry.md)记录了 HTTP/1.0 短连接复用和直播窗口过期两处故障。
修复后 OPPO 三轮六个场景均通过。CAP-LIVE 仍需光学测量源到屏幕的延迟。

产品源码清单 `3c2f1e5f` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。Android 仍有 14 组待完成。
[Android HLS 无节目时间戳的低延迟追帧](../../docs/superpowers/reports/2026-12-23-android-hls-window.md)复现了半速恢复后仍落后约 12 秒的问题。
修复后四轮 OPPO 真机测试通过，包含主动回看和返回直播。CAP-LIVE 的物理出屏延迟仍待验收。

产品源码清单 `adb9b474` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。Android 仍有 14 组待完成。
[Android HLS 时钟超前与自动追帧](../../docs/superpowers/reports/2026-12-23-android-live-skew.md)复现了约 3 秒的窗口距离被报告成 63 秒的问题。
修复后四轮真机对照通过。CAP-LIVE 仍需物理出屏测量。
12 个重复索引的 Android 报告继续由通过声明校验路径和摘要，清单详见本轮源码复核。

产品源码清单 `ab683a79` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。Android 仍有 14 组待完成。
[Android 自动识别 HLS 弱网与直播追帧](../../docs/superpowers/reports/2026-12-23-android-auto-hls.md)
记录了只传地址的点播在连续断开下由两次再缓冲降到零，以及设备时钟落后时的直播追帧修复。
真实网络切换、其他设备档位和物理出屏延迟仍需验收。

产品源码清单 `05c9ecb0` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。
[Android 低延迟自适应点播连续断网复测](../../docs/superpowers/reports/2026-12-23-android-vod-retry.md)
默认策略下，旧版 DASH 和 HLS 再缓冲分别为 3117 和 2958 毫秒。修复后各跑三次，均无再缓冲。
真实网络交接和其他设备仍需验收。Android 还有 14 行待完成。

产品源码清单 `5abbb43f` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。
[OPPO AV1 720p25 和 1080p25 复测](../../docs/superpowers/reports/2026-12-23-android-av1-25.md)
两个 25/1 规格均通过逐帧、公开入口、回环 HTTP 定位及各 10 分钟反复定位。
30000/1001 长测复跑仍触发资源保护，正式版继续拒绝。Android 仍有 14 行待完成。

产品源码清单 `ce6b86b8` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。
[OPPO AV1 1080p 分数帧率复测](../../docs/superpowers/reports/2026-12-23-android-av1-fps.md)
新增精确的 24000/1001 规格，原生及公开入口、回环 HTTP 定位和 10 分钟反复定位通过。
30000/1001 在长测中触发资源上限，正式版保留拒绝。Android 仍有 14 行待完成。

产品源码清单 `1a93437f` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。
[OPPO MPEG-PS 延迟音轨与音频中断复测](../../docs/superpowers/reports/2026-12-23-android-avc-gap.md)
修复本地 AVC 片头无音频时起播失败、音频恢复后进度倒退和短音轨片尾停滞。
12 个用例均自然结束，直接路径在指定区间内最大绝对偏差 55.334 毫秒。
新版 arm64 库通过 10 分钟软解反复定位测试。Android 仍有 14 行待完成。

## 2026-12-22 发布复核

产品源码清单 `dff124d8` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。
[OPPO MPEG-PS 片尾与首帧同步复测](../../docs/superpowers/reports/2026-12-22-android-avc-tail.md)
修复音轨先结束时硬解和软解停在约 4 秒的问题。12 秒样片均播放到最后一帧，
公开入口暂停、两倍速和回拖后均能自然结束。校准播放头并提前向硬解器提交
起始关键帧后，五轮两倍速对照的首帧最大绝对偏差为 62.311 毫秒。
Android 仍有 14 行待完成，解码与格式验收还需其他设备、固件和物理音画输出验证。

产品源码清单 `7fb2ca6d` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。
[OPPO MPEG-PS 蓝牙输出变速复测](../../docs/superpowers/reports/2026-12-22-android-avc-clock.md)
修复原生回退在变速后将新速度用于已播时段的问题。AVC 硬解切半速后不再倒退，
两倍速下画面时间戳与音频播放头的最大绝对偏差从 426 毫秒降至 103 毫秒。
Android 仍有 14 行待完成，解码及格式验收仍需其他设备、固件和物理输出证据。

产品源码清单 `e6c995dc` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。
[OPPO AV1 1080p30 软解开销与重复定位](../../docs/superpowers/reports/2026-12-22-android-av1-rate.md)
减少回退引擎定时唤醒和音频空写，保留原资源上限。指定固件和解码模块的 1080p30
两轮各播放 600 秒，复测 52 次定位后的画面检查通过。修正原生回退从蓝牙音轨
尚未消费 PCM 时就开始估算进度的问题。Android 仍有 14 行待完成，
解码与格式两组还需跨设备、固件及物理输出验证。

产品源码清单 `5b2342f5` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。
[OPPO RTMP 长播切换输出和 AV1 持续速度](../../docs/superpowers/reports/2026-12-22-android-route-soak.md)
修复播放中切到扬声器时整段 PCM 丢失造成的欠载，以及 AV1 触发 CPU 预警后持续慢播的问题。
RTMP 长播两次切换往返通过。720p30 长测有效区间平均约 0.998 倍速，1080p30 继续限制。
Android 仍有 14 行待完成，RTMP 还需外网 RTMPS 和电视长播。

产品源码清单 `3bcabbe6` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。
[OPPO HLS、DASH 连续断网恢复及 RTMP 长播](../../docs/superpowers/reports/2026-12-22-android-network-recovery.md)
修复托管 HTTP 分片等待响应头时断开后漏重试的问题，补足低延迟 DASH 自适应点播的预读余量。
RTMP 连续播放 660 秒及中断恢复通过。Android 仍有 14 行待完成，需补充真实网络交接、
其他设备、外网 RTMPS 和长播中的音频输出切换等证据。

产品源码清单 `4ab97a92` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。
[OPPO AV1 音轨中断恢复复测](../../docs/superpowers/reports/2026-12-22-android-av1-gap.md)
修复音频中途缺失后进度倒退和短缺口导致的音频计时偏差，覆盖暂停、倍速和双向定位。
Android 仍有 14 行待完成，CAP-DECODE 和 CAP-FORMAT 尚需跨设备、固件及物理输出验证。

产品源码清单 `82d4282d` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。
[OPPO AV1 音轨延迟起播复测](../../docs/superpowers/reports/2026-12-22-android-av1-delay.md)
修复首段音频被预读时进度前跳的问题，覆盖暂停、变速、双向定位和原有音轨对照。
Android 仍有 14 行待完成，CAP-DECODE 和 CAP-FORMAT 尚需跨设备、固件及物理输出验证。

产品源码清单 `14873a41` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。
[OPPO 无音轨 AV1 片尾与画面节奏复测](../../docs/superpowers/reports/2026-12-22-android-av1-silent.md)
修复无音轨视频集中提交画面和结束位置少报约一秒的问题。Android 仍有 14 行
待完成，CAP-DECODE 和 CAP-FORMAT 尚需跨设备、固件及物理输出验证。

产品源码清单 `0a338286` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。
[OPPO AV1 无声片尾进度复测](../../docs/superpowers/reports/2026-12-22-android-av1-tail.md)
修复音轨先结束时进度冻结，覆盖暂停、变速、双向定位和自然结束。
Android 仍有 14 行待完成，CAP-DECODE 和 CAP-FORMAT 仍需更多设备和物理输出证据。

产品源码清单 `0174998e` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。
[OPPO AV1 720p30 解码和输出节奏复测](../../docs/superpowers/reports/2026-12-22-android-av1-720p30.md)
覆盖本地与回环 HTTP、强制硬解拒绝、定位、片尾及十分钟长测。
Android 仍有 14 行待完成，其中 CAP-DECODE 和 CAP-FORMAT 还需其他设备、
固件及物理输出证据。

产品源码清单 `ad30d637` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。
[OPPO DASH 弱网恢复与前台内存通知复测](../../docs/superpowers/reports/2026-12-22-android-dash-repeat.md)
修复轻度内存通知在弱网恢复后造成的持续降档。Android 仍有 14 行待完成，
其中 CAP-ABR 还需验证真实网络交接和更多设备档位。

产品源码清单 `9b0e4d64` 对应 102 行。当时 52 行通过，50 行仍阻止发布。
其中 22 行待完成整组验证，28 行缺少外部条件。
[OPPO 前台蓝牙重连和自适应画质复测](../../docs/superpowers/reports/2026-12-22-android-route-abr.md)
修复蓝牙断开和重连后手动恢复直播时的位置前跳。Android REG-AUDIO 通过，Android 剩余 14 行。
多段 DASH 的二次降档仍需复核，真实网络交接未测。

产品源码清单 `ddad533a` 对应 102 行。当时 51 行通过，51 行仍阻止发布。
其中 23 行待完成整组验证，28 行缺少外部条件。
[OPPO 内存降档恢复和解码器验收](../../docs/superpowers/reports/2026-12-22-android-memory-decoder.md)
修复恢复内存预算后仍排除高档的问题。Android REG-DEC 和 ERR-08 通过，Android 剩余 15 行。
CAP-ABR 仍需真实网络交接和更多设备档位验证，REG-DIAG 仍需授权 DRM 诊断验证。

## 2026-12-21 发布复核

产品源码清单 `19128587` 对应 102 行。当时 49 行通过，53 行仍阻止发布。
其中 25 行待完成整组验证，28 行缺少外部条件。
[荣耀低延迟 HLS 点播弱网复测](../../docs/superpowers/reports/2026-12-21-android-hls-low-latency.md)
修正了带宽估计响应滞后，在静态自适应点播切档时预留 2 秒下载余量。直播与固定单档不增加预读。Android CAP-ABR 仍待真实网络交接、设备档位和异常降档复核。
[荣耀 HLS 自动选档与解码器回退](../../docs/superpowers/reports/2026-12-21-android-hls-abr.md)
修复 HLS 清单含音频码率时当前画质双选及内存压力误降档。真机验证自动降升档、固定高档和画质上限。Android CAP-ABR 仍待真实网络切换、其他设备档位和异常降档复核。
[荣耀 RTMP 异常恢复与长播](../../docs/superpowers/reports/2026-12-21-android-rtmp-recovery.md)
修复重连等待期间的暂停状态、缓冲计时与低延迟切换重复扣减重试次数。首次长播出现 2 帧丢弃，第二次完整播放 660 秒通过。Android CAP-RTMP 仍待外网 RTMPS、当前版电视和长时间路由切换复验。
[荣耀直播追帧与缓冲中暂停](../../docs/superpowers/reports/2026-12-21-android-live-catch-up.md)
修复 HLS 恢复原速后延迟追帧、HTTP-FLV 重连耗尽误报和缓冲中暂停状态。两种协议均复测停供后恢复，Android CAP-LIVE 仍缺端到端测量和冻结目标。
[荣耀 DASH 断流恢复与读取超时](../../docs/superpowers/reports/2026-12-21-android-dash-timeout.md)
修复分片传输一半后读取超时原因丢失，核对错误事件和状态，验证手动重新加载及 25 秒停供恢复。
Android CAP-ABR 和 REG-DIAG 仍有未验证场景。
[荣耀 DASH 分段恢复与弱网选档](../../docs/superpowers/reports/2026-12-21-android-dash-abr.md)
补齐分段错误、续传和断网恢复，新增通过 Android CAP-DASH。修正自动选档时的当前码率识别及跨段预热漏计帧数，
Android CAP-ABR 仍待复核异常降档和真实网络切换。
[荣耀 DASH 片尾回拖复测](../../docs/superpowers/reports/2026-12-21-android-dash-replay.md)
修复了多 Period 回拖后进度卡住的问题。42 项公开播放测试和 15 轮音画测量通过，新增通过 Android CAP-PERIOD。
[首轮复核](../../docs/superpowers/reports/2026-12-20-release-revalidation.md)通过 32 行，
[Android 网络、错误处理和会话复测](../../docs/superpowers/reports/2026-12-20-android-network-release.md)
新增通过 9 行。[荣耀 STF-AL00 缓冲复测](../../docs/superpowers/reports/2026-12-21-android-buffer.md)
通过 Android REG-BUF。原先需要重测的 12 行中，ERR-08 和 REG-DEC 仍需合格设备上的测量。
缓冲复测时使用两份 320×180 B 帧样片通过缓冲和定位断言。
[荣耀小尺寸 AVC 与音频焦点复测](../../docs/superpowers/reports/2026-12-21-android-avc-focus.md)
修复了 160×90 原片拒播，本地文件、回环 HTTP 和六项真实系统焦点测试通过。前台耳机重连仍需实测。
[荣耀 DASH 跨段与解码器恢复复测](../../docs/superpowers/reports/2026-12-21-android-dash-recovery.md)
修复了预热解码器身份提前切换和跨段停顿。两批 30 轮均达标，API 28 的硬解分类仍为未知。
[Apple 直播交接与弱网复核](../../docs/superpowers/reports/2026-12-20-apple-live-handoff.md)
记录了暂停交接死锁、HLS 滑窗过期、清晰度统计的修复，以及 TVS 分架构构建结果。
原 41 行已按差异复核。[TVS 16 KiB 分包与订阅恢复](../../docs/superpowers/reports/2026-12-20-android-tvs-16k.md)
验证了同版本 Node 候选库、三份 APK、255 个分包及 API 36 模拟器冷启动。
正式宿主仍需确认依赖来源并复验最终签名产物。
[脚本解析器交付和 CI 漏检复核](../../docs/superpowers/reports/2026-12-20-resolver-release-gate.md)
记录了两版 Flutter 的 Android 解析库与分包检查，以及工作流漏选修复。
九份冻结脚本和远程 CI 结果仍待补齐。
[Android TVS 订阅复核](../../docs/superpowers/reports/2026-12-20-android-tvs-subscription.md)
确认 Android ERR-01 范围仅含 TVS。修复网页片段误导入并验证冷启动恢复后新增通过 1 行。
交付 TVS 时需包含回执记录的解析器修复，播放器源码清单不包含外部宿主文件。
[杜比错误处理复核](../../docs/superpowers/reports/2026-12-20-dolby-rejection.md)
新增 Android、iOS、macOS 的 ERR-09 三行。原 42 行已按两处 Apple 源码差异复核。
映射画质、原生输出链和完整跨错误诊断仍待验收。
[重试与错误诊断复核](../../docs/superpowers/reports/2026-12-20-retry-diagnostics.md)
补充 Android 重试原因、异常链上限、三端错误提示与原有 45 行差异复核。
REG-DIAG 仍缺授权 DRM 等真实错误场景，本轮未新增整组通过。
[DASH 字幕切换与跨段恢复](../../docs/superpowers/reports/2026-12-20-dash-subtitle-recovery.md)
记录了选轨期间定位或再次切换、后续分段延迟和损坏的修复。macOS Release 对照播放通过，
Android 的 CAP-DASH 和 CAP-PERIOD 已在 12 月 21 日完成。Apple 两端这两项及三端 CAP-SUB 仍待整组验收。
[发布包运行时文件和 CI 复核](../../docs/superpowers/reports/2026-12-20-pub-runtime-files.md)
记录了九个包的正常打包与缺文件对照、包间依赖检查和主包清单变更时的原生任务选择。
正式分发和托管 CI 仍需复验。
[iPhone 16 真机播放复核](../../docs/superpowers/reports/2026-12-20-iphone16-playback.md)
记录了 34 项 XCTest、30 项 Release 集成测试、DASH 首轮及定向补验、73 项格式检查和 15 轮音画联合观测。
已校正 DASH 的旧断言，最低系统、长播及物理输出等整组条件仍未满足。
[iPhone 16 直播与 RTMP 验收](../../docs/superpowers/reports/2026-12-20-iphone16-live.md)
补齐三条公开订阅 RTMP、两条受控系统信任 RTMPS 路径、时间戳回退和回绕、编码拒绝的真机证据。
iOS CAP-RTMP 通过，iOS 剩余 16 行。三种直播协议已验证模式切换，CAP-LIVE 仍需冻结目标并复测相同弱网轨迹。
[iPhone 16 直播弱网复测](../../docs/superpowers/reports/2026-12-20-iphone16-weak-network.md)
补齐三种协议与两种模式的两轮同轨迹对照，修正单阶段回执被误计为完整测试的问题。
仍需确认分协议目标、校准物理输出和验证长期积压，未新增整组通过。
[iPhone 16 HLS 弱网恢复](../../docs/superpowers/reports/2026-12-21-ios-hls-refill.md)
复测流畅和低延迟模式各两轮，并按本次 iOS 播放恢复改动复核已通过的 46 行。
本次工程检查只覆盖直接播放的明文 HLS，iOS 仍有 16 行待完成。
[断流时切换模式的恢复](../../docs/superpowers/reports/2026-12-21-ios-hls-recovery.md)
复核从低延迟切回流畅时的内部暂停，记录两种初始模式各自的同轨迹前后对照。
仍需正式分协议目标、长期积压与物理输出验证。
[iPhone 16 线程优先级与音频重置](../../docs/superpowers/reports/2026-12-21-ios-audio-priority.md)
复测固定清单 34 条和专项 119 条，均通过。固定清单的优先级反转警告从 28 条降至零。
DASH 一次音画偏差达到 43.765 毫秒，超过 30 毫秒上限，跨段和真实音频路由验收仍待完成。
[iPhone 16 DASH 音画同步复测](../../docs/superpowers/reports/2026-12-21-ios-dash-sync.md)
移除 iOS 显示回调中重复的原生音频读取后，两批各 15 轮最大绝对偏差分别为 15.435 和 15.062 毫秒。
3,096 对采样均在原上限内。其他设备、长播和物理输出仍待验证。
下方按日期保留的设备记录只描述当时的验收范围。

判断当前结果时，先看 `releaseReady`、`currentPasses` 和 `blockerCounts`。
`verificationCounts` 统计登记的验证状态。产品源码再次变化时，只有此前通过的行
会以 `source_changed` 阻塞并提示复核。其他行保留原原因和具体动作。所有行仍需
匹配同一份完整源码清单，任何源码不一致都会令当前通过数归零。

## 台账和源码范围

`inventory.json`记录审核基线commit、需求文档hash、源码/制品文件清单、报告hash、
各组独立的implementation和verification及下一步动作。报告存在、编译成功、
历史单项通过、模拟器成功均不能自动把整组改为passed。历史单项通过留在报告，`not_run`意为**尚未完成当前整组共同验收**，不抹去已执行子项。
`failed`保留已知必需项失败，具体组及最新后续动作以台账为准；`external_missing`
列授权/原始参考/物理链/最低OS/Intel/正式性能目标等缺项。具体问题见对应报告。
实现状态implemented也不意味着性能或设备验证完成。

源码范围：Git可见的`packages/`全部文件（排除名为`example`、`test`、`tests`、
`Tests`的目录）及根`pubspec.yaml`/`pubspec.lock`，包含原生制品和各包依赖声明、
未忽略的新增文件及删除。版本化framework链接同时绑定链接文本与范围内目标文件；
越界/缺失目标拒绝。源码hash为按键排序、紧凑ASCII JSON文件hash表的SHA-256。
文档/测试或单纯HEAD变化不使未改产品源码失效；产品源码、依赖或制品变化则令
`sourceMatches=false`、`currentPasses=0`并阻止ready，保留原验证状态和历史证据。
此范围不宣称覆盖外部TVS checkout、已忽略的构建输出、机器环境或远程服务；
实际消费者/CI验收必须绑定它们使用的具体制品和运行条件。

需求表新增、重复、遗漏、平台错配、未知状态、证据修改/缺失、重复JSON键、非有限数、
超限JSON及路径越界均被拒绝。证据引用使用仓库内相对普通文件，不跟随符号链接。
失败CLI只输出固定提示，不回显载荷、路径或异常。默认JSON上限1MiB；证据/单源码
16MiB，源码累计256MiB；路径数/条目数均有界。大原始日志应使用分片及可审核清单，
不能把超限报错当验收失败或自动删去证据。

## 完整验收声明

历史报告的kind为`report`，不能直接成为通过凭据。将某组改为passed之前，必须
完成该组全部适用子行的人工证据复核，implementation=implemented，并增加
kind=`acceptance`的独立JSON，row.acceptance必须引用它。格式如下（这里是结构说明，
不是现有验收证据）：

```json
{
  "schemaVersion": 1,
  "requirement": "CAP-DASH",
  "platform": "macos",
  "sourceHash": "<当前已验证源码清单的SHA-256>",
  "requirementsHash": "<已验收需求文档的SHA-256>",
  "coverage": "full",
  "outcome": "passed",
  "checks": [{"id": "<已完整复核的子项ID>", "outcome": "passed"}],
  "artifacts": [{"path": "<仓库内证据文件>", "sha256": "<该文件SHA-256>"}]
}
```

检查器要求身份、完整覆盖声明、冻结sourceHash及requirementsHash一致，非空/不重复checks全为passed，
每份artifact存在且hash相符。失败/跳过/部分范围不得写成完整声明。门槛行用对应
PERF-BASELINE / RELEASE-CONSUMERS / RELEASE-CI及platform=all。
这是**经人工审阅的验收声明校验器**，不理解每种原始日志、不能证明声明真实，也不
自行证明画质、授权、物理输出或性能数字。`releaseReady`仅表示所登记完整声明在此
源码范围内齐备。发布、标签、上传仍需明确发布指令。

维护时先复核变化和影响范围，再更新源清单/报告hash及必要行；不要自动将新源码
或新报告重新盖章为通过。重新计算source_snapshot可用于生成待审核清单；更新后
旧sourceHash或requirementsHash验收声明必须重新验证，不能只改它的hash。性能门槛只有按需求第7节
取得合格基线并在优化前冻结版本化目标才可通过。现有公开首帧事件smoke、暂停回读
和历史有限长播均不能伪造成这一完整门槛；本轮没有创建虚构thresholds.json数字。

当前产品决定以需求v2.2为准：PD-01、PD-02、PD-03均已确认。历史P08计划中的
“PD-02/03尚未确认”不是当前阻塞；具体DRM/Dolby/设备/参考缺口仍需独立解决。

## 2026-12-02 OPPO CPH2065 真机验收

Android ERR-08 和 REG-DEC 已通过整组验收。CPH2065（Android 12，API 31）的独立测试包为指定的 FFmpeg H.264 样片启用软解。进程在 270.2 毫秒内累计消耗 615 毫秒 CPU，超过 600 毫秒预算，公开接口报告会话级 `resource.exhausted`。同一控制器随后加载音频并 seek，播放超过 8.5 秒。[进程预算与恢复回执](../../docs/superpowers/reports/evidence/2026-12-02-android-cph2065/process-budget.json)

生产 Android 插件在强制硬解策略下播放两段 DASH。公开状态先报告 `c2.mtk.avc.decoder`，进入 640 像素宽的 HEVC 段后报告 `c2.mtk.hevc.decoder`，回跳至 300 毫秒时重新报告 AVC 硬解并继续播放。短片的下一段预热可使名称提前变化；回执同时保留首次单点采样、超时尝试和最终连续状态。[解码器重建回执和状态序列](../../docs/superpowers/reports/evidence/2026-12-02-android-cph2065/decoder-recreation.json)

TVS 1.2.9 正式 arm64 APK 的独立包名副本通过 ERR-01。HTTP 200 返回 HTML 时分别提示未添加订阅、未更新频道，产生不同编号。刷新失败后冷启动仍有 2 个频道，恢复有效 M3U 后冷启动读到 3 个。手机原装 TVS 1.1.9 的 APK 哈希前后一致。Android ERR-01 仍待其余消费端分发包。[订阅截图与包身份](../../docs/superpowers/reports/evidence/2026-12-02-android-cph2065/tvs-subscription.json)

## 2026-12-02 iPhone 与 M1 Mac Release

iPhone 和 M1 Mac 的 ERR-01、ERR-02、ERR-03、ERR-04、ERR-05、ERR-10、ERR-11、ERR-12 已完成整组验收。两端正式包均复验了直播 HTTP 403 的界面提示、日志编号和恢复播放。iOS 模拟器 104 个、Mac 原生 95 个用例通过。iPhone 最终构建的 DNS 复跑遇到返回地址的网络，负解析实测取自会话定时器变更前的修复快照。[实机回执及源码复核](../../docs/superpowers/reports/2026-12-02-apple-release-followup.md)

## 2026-12-02 小米电视正式包完成 Android ERR-10 验收

在 80 秒点播节目中，第一段 WebVTT 正常显示；向第二段拖动时，源端返回 HTTP 200 和损坏的字幕内容。修复前蓝色视频继续播放，字幕消失，界面没有错误提示。TVS 现按当前播放源和会话监听字幕失败事件。最终正式 armv7 APK 的 SHA-256 为 `e8ad76cb3a9d60e5776136b6a40c810859ad2a16a455021140fab9c56b11f493`。两个独立进程均出现“无法识别字幕内容”，屏幕编号分别为 `tvs-970b4d6b60701340` 和 `tvs-91c215bd32e26bf6`，与同进程的 `subtitle.malformed`、`scope=command`、`retryable=false` 对应。回跳到健康分片后，同一会话再次显示字幕。[修复前后回执、原图与回归记录](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-remaining-sweep/subtitle-window.json)

Android ERR-10 整组通过。位图解码回调失败及其过期回调有独立的受控 SDK 回归；正式包直接测到的是读取失败、对象缺失、运行中解析失败与正常图形合成。[整组验收声明](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-remaining-sweep/err10-acceptance.json)

电视原机没有文件选择器，通过播放器加载外挂字幕时提示“无法打开字幕文件，请重新选择”。临时测试选择器提供自有文件后，正式包分别覆盖了缺字库时的字体回退、不支持的垂直字体、字体种类和文件大小上限、损坏 ASS、无法读取的 SUP 和缺图形对象的 PGS。替换失败后保留原字幕，视频中的白块持续交替。另在明文 PQ 色条上读到了 ASS 字符；受保护 HDR 与实际面板亮度仍待验收。[字幕与画面回执](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-remaining-sweep/subtitles.json) · [本机逐组范围](../../docs/superpowers/reports/2026-12-02-android-mitv-remaining-sweep.md)

## 2026-12-02 小米电视点播订阅热切换

旧正式包在切回原点播订阅时显示超时。修复包在小米电视前台分别用标准订阅和普通 HTTP 订阅完成往返切换，四次均核对了选中订阅、目标首页和进程号。测试源已移除，电视保留原订阅和最终签名包。[正式 armv7 实机复验回执](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-vod-hot-switch/receipt.json)

## 2026-12-02 小米电视正式包 DASH、直播时钟与设备条件

同一份静态 MPD 在旧正式包的普通订阅入口只收到两次清单请求，电视报告媒体格式不受支持。让脚本直接返回这份清单时，电视显示了两个 Period 的标记画面。修复后，TVS 普通订阅将原始清单地址交给原生 DASH 播放器。签名 armv7 APK 覆盖安装后回读的 SHA-256 为 `3ebf1e8daa58d1a47b5479ea5dd061a69e11cd785ed6c30700cb7fd2af77fbc6`。该入口收到 23 次清单和分段请求，画面依次出现绿、蓝、黄、青。SegmentList、SegmentBase 两种清单均收到 206 范围响应，跨 AVC/HEVC、轨道增减和时间间隙的逐案请求与画面已归档。固定档位策略、实际声轨切换和物理音画同步分别验收。[DASH 实机回执](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-remaining-sweep/dash.json)

TVS 点播入口另使用两段各 40 秒的节目。起播显示绿色，从第一段向前拖动后连续五张截图为蓝色，向后拖回后连续五张为绿色。将播放位置移到边界前，同一会话连续采到三张绿色和六张蓝色画面。[点播双向拖动、请求与跨段截图](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-remaining-sweep/vod-dash.json)

同一实时 H.264/AAC 编码源分别通过 HLS、HTTP-FLV、RTMP 接入。每种协议在流畅优先和低延迟模式下各取六个不同的递增源帧号，共 36 个。回执给出从生成源帧到 ADB 抓屏的时间上下界；面板出光时间与正式性能目标仍待测定。[逐帧时钟与截图](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-remaining-sweep/live-clock.json)

正式包另在九个独立进程执行了 JS-01 至 JS-09 的自有替代脚本。每例都获取了 HLS 清单与分片，并在电视上显示了对应色标。涉及请求头、参数及签名的用例同时核对了对端观测。原脚本归档校验为 0/9，CAP-JS 保留外部缺项。[九组实机交接与截图](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-remaining-sweep/script-handoff.json)

本轮 API 28 固件仅枚举了 48 kHz 双声道内置扬声器。系统温度数组为空，SurfaceFlinger 报告 HDR10 能力。TVS 公开预置订阅当前返回 18,774 字节 HTML，找不到可用于业务抽验的 RTMP 频道行。原订阅还缓存了 20,994 个频道，分组和线路菜单未给出可定位到原附件的 RTMP 地址。受保护输出、外接音频、代表性业务 RTMP 和原脚本仍保留原验收状态。[设备与输入条件](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-remaining-sweep/device-scope.json)

## 2026-12-02 小米电视正式包 RTMP 时间戳、编码与协议边界

TVS `65e9778` 的正式 armv7 包在小米电视上验证了两次 RTMP 时间戳变化。H.264/AAC 出现红色画面后，视频时间戳从 6459 毫秒回到 0；纯 H.264 流以每帧 50 毫秒从 4294967257 自然回绕到 11。对端持续提供媒体，播放器在两次变化后各重新连接一次并显示绿色画面。退出直播后，对端确认连接关闭，随后八秒均无重连。CAP-RTMP 仍待代表性订阅和其他设备、流组合验收。

同一正式包播放 H.264/MP3 时，服务端收到一次连接，电视提示“媒体格式无效或不受支持”。同一端点改用 RTMPS 后，电视提示“播放器不支持该地址的网络协议，请更换线路”，服务端收到零次连接。两个屏幕编号分别与同进程的 `container.unsupported` 和 `network.protocol_unsupported` 一致。REG-DIAG 已补充这两类诊断，其他错误类别仍待验证。[实机回执、连接记录与截图](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-rtmp-timestamps/results.json)

## 2026-12-02 小米电视正式包完成 Android ERR-02 验收

TVS 在实际发生上游域名解析失败时记录播放线路与参考编号。修复版 armv7 APK 的 SHA-256 为 `0fb6067bd52fe82ac3312fda190a67b166fd2524a7078456cc8337de70031107`，与电视覆盖安装后回读的摘要一致。在两个独立进程中直接播放失败域名，以及经 302 跳转、打开 HLS 清单、请求分片和无扩展名媒体时，界面均显示“无法解析播放服务器地址”，参考编号与同进程的 `network.dns_failed` 日志吻合。受控重定向端点从修复前的四次请求降至一次。真实 500、502、404 保留各自的 HTTP 提示。首线路 DNS 失败后，后一线路的真实 500 及成功出画面分别通过复验。[实机回执](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-err02-dns-fix/results.json) · [整组验收声明](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-err02-dns-fix/acceptance.json)

## 2026-12-02 小米电视正式包 DNS 与 RTMP 故障验收

Android ERR-02 在 TVS 正式 armv7 包（`e75f17b`）上验收失败。电视系统无法解析测试域名，但两个冷启动进程直接播放该地址时，以及第三个进程经 HTTP 302 跳转到同一地址时，用户提示均为“播放服务器发生错误（HTTP 500）”。三个屏幕编号均对应同进程的 `network.http_status.500`。受控重定向端点四次均返回 302。真实 404 对照正确显示资源未找到。需修复 DNS 失败原因在消费端媒体代理中的传递，并在签名分发包上复验。[DNS 失败回执与 HTTP 对照](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-distribution-dns-rtmp/dns.json)

Android ERR-06 整组通过。首帧前的握手失败只发起一次连接，界面显示“启动播放／RTMP 连接建立失败”。播放开始后，FFmpeg 对端连续四次切断已建立的流。前三次自动重连分别显示绿色、蓝色和黄色的新画面，第四次断流后界面显示“播放中断／RTMP 直播连接已断开”，参考编号与原生日志一致。对端保持可用，13 秒观测期内没有继续自动重连；随后手动选台成功显示第五种颜色。另用 MediaMTX 核实了已出首帧、恢复握手连续被拒绝时的阶段和终态错误。当前源码的 93 项 Android JVM 回归和 TVS 的 71 项消费端回归通过。[RTMP 实机记录](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-distribution-dns-rtmp/rtmp.json) · [ERR-06 整组声明](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-distribution-dns-rtmp/err06-acceptance.json)

## 2026-12-02 小米电视正式包多线路失败与订阅返回网页验收

Android ERR-11 整组通过。小米电视上的 TVS 正式 armv7 包（`e75f17b`）在两个独立进程中各测试 10 条线路。两条在地址检查时跳过，其余八条依次发起播放请求。界面按序保留前八项，并注明另有两次失败。两轮显示的 12 个 HTTP 错误参考编号均与同进程原生日志一致。另一次冷启动只配置 RTSP 和 UDP，界面列出了两个跳过原因，测试源未收到媒体请求。[ERR-11 整组验收声明](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-distribution-err11-err01/err11-acceptance.json)

Android ERR-01 已通过 TVS 正式包的新增和刷新场景。同一订阅端点返回 HTTP 200 的 HTML 时，新增提示“本次返回网页内容，未添加订阅”，刷新提示“本次返回网页内容，未更新频道”。冷启动后，新增项未写入，已保存的三个频道仍在，其中一个已验证恢复播放。ERR-01 仍待其余消费端复验。REG-DIAG 已补充这些多线路故障的日志脱敏证据，其他错误类别仍待验收。[实机回执、截图与日志编号](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-distribution-err11-err01/results.json)

## 2026-12-02 小米电视正式 armv7 包完成 Android ERR-12 验收

TVS `e75f17b` 按分发配置构建为 `com.example.tvs` 1.2.9（1002），签名与已发布的 v1.2.9 一致。小米电视覆盖安装后，回读 APK 的 SHA-256 为 `86ddf1a99107fcfc9d5c052fbfd513ff37a7fa173ddf65a89daedc3db63227d8`。

两个独立进程从直播界面打开使用旧字符编码文件名的频道，均显示“启动播放”。屏幕编号 `tvs-04a9afe9fba99e0d` 和 `tvs-f225c8eb069c1e90` 分别与同进程 `stage=opening, code=unknown` 日志一致。加载中退出后，旧频道的 403 返回时仍停留在首页。换台后，迟到的 403 也未覆盖新频道的 404 编号或已显示的视频画面。分发包使用 TVS 锁定的播放器依赖，另在台账冻结的播放器源码上通过了 98 项相关 JVM 回归。Android ERR-12 已登记为 `passed`。[实机回执与截图](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-err12-final/results.json) · [整组验收声明](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-err12-final/acceptance.json)

## 2026-12-02 Apple RTMP 握手、断流与恢复

iPhone 16 的签名 Release 包和 M1 的 Debug 包分别连接 MediaMTX 1.21.1 与 FFmpeg 9.0.2，iOS、macOS 的 ERR-06 均通过。握手期间断开只产生一次连接并返回 `network.rtmp_handshake_failed`。首帧后断流，原会话三次收到 `network.rtmp_disconnected` 重试事件，延迟依次为 500、1000、2000 毫秒。每次恢复后均有新的已接受首帧，播放进度继续前进。第四次断流返回 `network.retry_exhausted`，对端保持可用的 13 秒内没有新连接，手动重新播放后收到新会话首帧。M1 与 iOS 模拟器各通过 14 项原生故障恢复测试。[四组回执和连接计数](../../docs/superpowers/reports/evidence/2026-12-02-apple-rtmp/faults.json) · [iOS 声明](../../docs/superpowers/reports/evidence/2026-12-02-apple-rtmp/ios-err06-acceptance.json) · [macOS 声明](../../docs/superpowers/reports/evidence/2026-12-02-apple-rtmp/macos-err06-acceptance.json)

两台设备通过独立计数的代理持续播放同一条 H.264/AAC 流。iPhone 16 实测 600.280 秒，M1 实测 600.433 秒。每端 120 次采样均为同一会话、进度递增、重缓冲计数为零。每端只建立一条媒体连接，停止后均回到空闲，对端确认连接关闭。M1 与 iOS 模拟器还各通过 43 项传输回归，覆盖时间戳、RTMPS 握手与证书、暂停及取消。CAP-RTMP 仍待代表性订阅抽验和系统受信任 RTMPS 端点的真机播放。[长播采样和原生回归](../../docs/superpowers/reports/evidence/2026-12-02-apple-rtmp/sustained.json)

两台实机还分别访问了使用自签证书的 RTMPS 对端。服务端均只收到一次 TLS ClientHello；客户端返回不可重试的 `network.rtmp_tls_failed`，没有建立播放会话。[证书测试及复跑说明](../../docs/superpowers/reports/evidence/2026-12-02-apple-rtmp/README.md)

## 2026-12-02 Apple 脚本解析与播放器交接

iPhone 16 的签名 Release 包和 M1 的 Debug 包分别运行两轮，九组替代脚本每轮均通过。每组连续解析两次，直接使用第二次返回的地址和请求头加载本地 HLS。AVPlayer 收到了对应会话的首帧，停止后 200 毫秒内没有迟到首帧。涉及宿主 HTTP 的八组均观察到取消后连接关闭，纯本地签名的 JS-09 没有发起宿主请求。M1 原生清理回归确认 60 个运行时和 60 个上下文全部释放。[逐脚本实机回执](../../docs/superpowers/reports/evidence/2026-12-02-apple-script-handoff/results.json)

冻结原件归档的本次预检为 0/9。iOS、macOS 和 Android 的 CAP-JS 均列为缺少外部输入，待恢复九份 SHA-256 匹配的原件后，再逐份执行受控解析与播放器交接。[归档预检结果](../../docs/superpowers/reports/evidence/2026-12-02-apple-script-handoff/archive-preflight.json)

## 2026-12-02 严格硬解切段与重建验收

iPhone 16 与 Apple M1 的 REG-DEC 均已通过。两端在同一会话中以 `hardwareRequired` 播放 AVC，自然切至 HEVC，再向前段 seek 回 AVC，三处均报告 VideoToolbox 硬解。iPhone 16 的签名 Release 包连续三次冷启动，每次 5 项通过。M1 通过相同的 5 项。iOS 模拟器 15 项、M1 原生 18 项回归均通过，覆盖未知或软件解码器的拒绝、原会话保留与重建后的迟到帧处理。资格配置允许的软解超限后恢复 AVC 硬解，沿用同一产品源码的实机回执。[iOS 声明](../../docs/superpowers/reports/evidence/2026-12-02-decoder-regression/ios-acceptance.json) · [macOS 声明](../../docs/superpowers/reports/evidence/2026-12-02-decoder-regression/macos-acceptance.json)

小米电视（API 28）的 Media3 会话报告 `unknown`。以严格策略重新加载同一 AVC 源时返回 `decoder.unavailable`，原会话仍可播放，seek 后实测进度为 8.514 秒。另有 60 项 Android JVM 解码回归通过。Android REG-DEC 仍待能提供独立硬件分类的真机验证严格加载、切段及解码器重建。[三端回执、复验条件及早期失败记录](../../docs/superpowers/reports/evidence/2026-12-02-decoder-regression/results.json)

## 2026-12-02 三端 API、请求策略与会话生命周期验收

Android、iOS、macOS 的 REG-API、REG-NET、REG-LIFE 共 9 项已绑定受审提交 `01124849` 的产品源码。TVS `e75f17b` 的 9 个播放器依赖均解析到受审工作区，原有消费者测试通过 174 项。Player、Session、平台接口、Android 与 Apple 适配器以及投屏适配器合计通过 416 项契约测试。与上一发布基线逐文件比对，Dart 库中只有解码与资源错误的用户提示文案发生变化。公开签名、能力枚举、Pigeon 定义和包版本声明一致。[消费者、契约与迁移审计](../../docs/superpowers/reports/evidence/2026-12-02-api-network-lifecycle/contracts.json)

小米电视（API 28）通过 23 项公开播放用例，覆盖候选首帧隔离、原生回调确认、HLS 与 DASH 跨域后返回原域的凭据处理、403 请求次数和停止后的旧事件。JDK 17 原生测试通过 103 项，涵盖刷新与恢复共用预算、候选回滚和许可证迟到响应。测试包使用前台窗口常亮标志并在验收后卸载。原 TVS 安装包哈希一致。[Android 台账与前台中断记录](../../docs/superpowers/reports/evidence/2026-12-02-api-network-lifecycle/android.json)

iPhone 16 签名 Release 包与 M1 Debug 各通过 20 项公开播放用例，包括替换中旧会话继续播放、回调等待确认、跨域凭据以及旧 DASH 响应迟于新会话返回。iOS 模拟器原生测试通过 92 项，M1 原生测试通过 91 项。M1 曾在 MPEG-PS 加载时返回一次 `platform.unavailable`，整组复跑与该用例另三次独立复跑均通过，首次失败原因待定。[iPhone 与模拟器记录](../../docs/superpowers/reports/evidence/2026-12-02-api-network-lifecycle/ios.json) · [M1 回执及复跑记录](../../docs/superpowers/reports/evidence/2026-12-02-api-network-lifecycle/macos.json)

## 2026-12-02 当前发布源码复核

受审提交为 `b463413f`。与 Apple 解码资格测量时的产品源码逐文件比对，唯一差异位于 Android HTTP 请求取消实现。iPhone 16 的签名 Release 包复跑通过 3 项 DVD 与资源恢复用例、4 项严格策略用例。M1 复跑通过签名 Release 资源恢复用例与 17 项当前源码 XCTest。iOS 和 macOS 的 ERR-08 完整声明均已绑定此快照。[Apple 源码比对与设备回执](../../docs/superpowers/reports/evidence/2026-12-02-release-source-review/apple-decoder.json)

小米电视的独立 ARMv7 Release 消费端使用真实解析器和 TVS 的提示、参考编号与诊断函数。两次冷启动各通过 6 项，覆盖脚本执行期限、等待 HTTP 时超时及取消、缺少宿主接口、无效结果、HTTP 403 及恢复。结合此前在相同产品源码通过的 HLS 与 DASH 八类 403 和本轮许可证边界回归，Android ERR-03、ERR-04、ERR-05 已绑定当前源码。原生清理测试确认 60 个上下文及运行时均已释放。[Android 回执与构建输入](../../docs/superpowers/reports/evidence/2026-12-02-release-source-review/android-errors.json)

iPhone 16 和 M1 各通过 5 项目标缓冲测试与 3 项 HLS 凭据回归。缓冲账本、准入与重建 XCTest 在 iOS 模拟器通过 24 项，在 M1 通过 23 项。两端 REG-BUF 已重新验收。Android REG-BUF 在小米电视（API 28）独占前台复跑 7/7 通过，JVM 准入测试 5/5 通过。HTTP 中断后从第 263069 字节续传一次，seek 后进度达到 14.623 秒。重叠会话停止后，系统采样中测试进程的 AVC 解码器占用归零。远端 `main` 最近通过的 CI #195 对应 `35eef8c2`，继续作为历史回执保留。[缓冲验收记录](../../docs/superpowers/reports/evidence/2026-12-02-release-source-review/bounded-buffer.json)

## 2026-12-01 解码错误与会话恢复

iPhone 16、Apple M1 和 OPPO API 31 均验证了严格硬解拒绝 High 4:4:4 AVC 换源后原会话仍可 seek。Apple 还验证了有效 AV1 Professional 12-bit 返回 `decoder.unavailable`，封装与码流冲突返回 `decoder.video_configuration_invalid`。[首轮回执与样本](../../docs/superpowers/reports/evidence/2026-12-01-decoder-errors/results.json) · [Apple 复验](../../docs/superpowers/reports/evidence/2026-12-01-decoder-errors/apple-followup.json)

iPhone 16 的已签名 MPEG-2 资格配置和 M1 的 AV1 诊断宿主均在软解出首帧后，以实际进程 CPU 负载触发会话级 `resource.exhausted`。同一控制器随后以强制硬解播放 AVC 并越过 8.5 秒。iPhone 诊断宿主的进程 CPU 峰值为 427.624 毫秒，超过 399 毫秒预算。[诊断宿主与构建记录](../../docs/superpowers/reports/evidence/2026-12-01-decoder-errors/apple-followup.json)

iPhone 16 已在同一签名 Release 构建的两个独立进程中完成 DVD 资格测量。两轮各完成 99 次 seek 循环、持续播放超过 1,204 秒，均为正常热状态，循环观测零丢帧。普通插件入口使用签发的配置播放原始 MPEG-2 本地文件和带鉴权的 HTTP Range，强制硬解返回 `policy.unsupported`。实际进程 CPU 超限后，公开接口上报会话级 `resource.exhausted`，同一控制器恢复 AVC 硬解并 seek 播放越过 8.5 秒。[iPhone 真机验收与资格配置指纹](../../docs/superpowers/reports/evidence/2026-12-01-decoder-errors/iphone-dvd-qualification.json)

M1 的两个独立 Release 进程各完成 1,204 秒 AV1 长播。每轮的暂停预览层显示 1 帧，另一可见定时层显示 28,903 帧，零丢帧、零损坏、零过期时钟采样。签发档位后，普通插件入口使用同一对解码镜像，通过本地和 HTTP 206 播放；两路各完成 7 次颜色回读与 11 次系统观测。实际进程 CPU 超限后，Flutter 收到会话级 `resource.exhausted`，同一控制器恢复 AVC 硬解。此前的显示层标识缺失、锁屏和丢帧记录保留在同一份回执中。[M1 Release 资格与公开播放记录](../../docs/superpowers/reports/evidence/2026-12-01-decoder-errors/macos-av1-qualification.json)

Android 的受控帧预算测试此前已在 OPPO API 31 和小米电视 API 28 真机通过。新增 Flutter 用例在 API 36 模拟器上实测 540.8 毫秒内使用 628 毫秒进程 CPU，收到会话级资源错误，随后同一控制器恢复音频播放。这条用例的真机复验仍待设备连接。台账保留上一源码快照的四项完整通过记录。[Android 设备回执与观测数值](../../docs/superpowers/reports/evidence/2026-12-01-decoder-errors/android-process-budget.json)

## 2026-12-02 小米电视错误处理复验

MiTV-MTTP0（Android 9，API 28）通过 6 项公开接口测试。脚本执行超时后可复用同一解析器；HTTP 请求超时或主动取消后，回环服务端先观察到断连，随后解析器再次成功。缺少宿主接口和无效返回值分别产生对应的不可重试错误，两者均保留本次操作的诊断 ID。强制 AV1 硬解时，播放器返回不可重试的 `decoder.unavailable`。ERR-08 的进程 CPU 超限与恢复仍需 API 29 或更高版本的真机。[逐项测试回执](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-errors/results.json)

小米电视完成两轮独立冷启动，每轮 11/11 通过。HLS 主清单、子清单、密钥、分段和 DASH 清单、索引、初始化段、媒体分段分别返回 403 时，播放器均只请求被拒资源一次，报告不可重试的 `network.http_forbidden`。恢复访问后，同一控制器重新加载并取得首帧。JVM 用例复现了并发结束请求时批量取消抛出的 `NoSuchElementException`。修复后，38 项相关 JVM 用例全部通过。[真机两轮、首次失败与 JVM 回执](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-http-403/results.json)

基于播放器 `c09ede77` 和 TVS `ff51afb5` 的独立 Release 消费端在同一台电视上冷启动两轮，每轮 8/8 通过。TVS 的直播控制器和原生播放会话处理了 HLS、DASH 各四类 403。每次拒绝只触发一次带凭据的请求，用户提示包含检查源权限的建议和原生诊断编号。恢复访问后重新播放均收到匹配会话的首帧。验收包使用本地调试密钥签名，已在复验后移除。电视原有 TVS 安装包的 SHA-256 前后一致。[Release 消费端逐项回执与构建输入](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-release-consumer/results.json)

ERR-11 和 ERR-12 在独立 Release 消费端冷启动两轮，每轮 5/5 通过。10 条线路中，2 条在地址校验阶段跳过，8 条按序各打开一次。403 各请求一次，404 在 Media3 默认策略下各请求四次。用户提示和诊断均按序列出前 8 条，并注明另有 2 条失败。换台、停止和释放均使旧请求断连；旧结果返回后，新频道的 404 或空闲状态保持正确。新频道取得首帧后再交付旧频道的 403，也未打断播放。[小米电视 Release 逐项回执](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-live-errors/results.json)

ERR-12 未知异常在小米电视上冷启动复验两轮。受控原生异常覆盖启动、首帧后的播放中断和两次同线路重连。8 次失败均记录了正确阶段，每次的用户提示、TVS 诊断与 Android 日志共用一个独立编号。普通 Dart `StateError` 在启动阶段两次均显示“视频加载失败”，诊断为 `stage=opening, code=unknown`，两处均缺少关联编号。该轮记录为失败。[未知异常逐次回执和日志](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-unknown-error/results.json)

TVS 修复后，同一台小米电视用相同 Release 探针冷启动两轮，每轮 5/5 通过。普通 Dart `StateError` 在启动阶段各生成一个独立的消费端编号，用户提示、逐次诊断和同进程 TVS 日志三处一致。8 次原生异常仍沿用对应的原生编号。此前缺号子项已通过，Android ERR-12 整组仍待分发包验收。[修复后两轮回执及日志](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-stateerror-fix/results.json)

小米电视已使用 TVS 更新渠道发布的 `v1.2.9`（armv7，版本码 1002）执行黑盒验收，电视安装包 SHA-256 与发布资产一致。加载中退出后，旧源返回 403 时仍停留在首页；换台后，迟到的 403 未覆盖新频道的 404 编号，也未打断已显示的新频道测试画面。该分发包发布早于 TVS 修复 `e75f17b`，本轮没有在正式包触发并核对普通未知异常的阶段和编号。整组待含修复的正式 APK 复验。[分发包身份、请求时序与屏幕回执](../../docs/superpowers/reports/evidence/2026-12-02-android-mitv-distribution-err12/results.json)

## 2026-12-01 缓冲策略验收

REG-BUF 的 Android、iOS 和 macOS 三行已绑定到当前产品源码。iPhone 16 和 Apple M1 验证了候选加载与 seek 重叠、HTTP-FLV 重连时的硬解播放和共享额度。OPPO API 31 验证了强制上限在候选请求前被拒绝，并核对了普通 Media3 播放在恢复和 seek 后的分配器采样。连同 RELEASE-CI，该源码快照的 102 行中有 4 行通过。[Apple 验收记录](../../docs/superpowers/reports/evidence/2026-12-01-apple-bounded-buffer/results.json) · [Android 验收记录](../../docs/superpowers/reports/evidence/2026-12-01-android-bounded-buffer/results.json)

## 2026-12-01 主分支 CI 验收

`35eef8c2` 的全量托管 CI #195 通过，包含发布门禁。已逐项核对 15 个作业的结论和 5 份归档的 SHA-256，两个可选真机作业按配置跳过。台账已将 `RELEASE-CI` 的完整声明绑定到此次通过的产品源码快照。Apple 消费端、真机与 RTMP 的本地回执作为各自需求的分项证据登记。[CI #195](https://github.com/yuluoos/yl_player/actions/runs/46596530373) · [CI 完整验收声明](../../docs/superpowers/reports/evidence/2026-12-01-main-35eef8c2/release-ci-acceptance.json) · [本地验收结果](../../docs/superpowers/reports/evidence/2026-12-01-apple-live-errors/results.json)

## 2026-11-27 主分支 CI 验收

`68bd5a07` 的全量 CI #188 通过了全部必需托管作业和发布门禁。五份归档均下载核对了 SHA-256。
本次登记的完整声明仅覆盖 `RELEASE-CI`。Android API 24 和 iOS 真机作业按配置跳过，硬解验收仍跟随各自的真机回执。
产品快照相对上一基线的变化限于六个 ISO 源文件及范围请求测量工具。其余 101 行保留原验收状态。
[全量 CI #188](https://github.com/yuluoos/yl_player/actions/runs/45942757467) · [CI 完整验收声明](../../docs/superpowers/reports/evidence/2026-11-27-main-68bd5a07/release-ci-acceptance.json)

## 2026-11-05 台账同步

审核基线更新为 `5bbcd1fd`，源码清单同步到该提交，修正 `platform-support.md`
报告哈希。源码清单相比此前有59个文件身份变化；本次更新仅登记当前待验收源码，
不把历史制品的通过结果迁移到当前构建，也不改变任何组的实现/验收状态。

- iOS CAP-ABR、CAP-DASH、REG-NET、REG-BUF 引入[弱网综合记录](../../docs/superpowers/reports/2026-11-03-ios-dash-rebuffer.md)
  的最终结果：同签名制品在服务端满载排队条件下，25秒媒体正文断流的连接复用和
  逐请求关闭两轮均通过，公开画质五阶段也通过。最低系统、跨设备、重复长播及
  物理音画同步仍待验收；主动拒绝连接的混合故障及历史无线单播根因继续独立保留。
  两个已达20条引用上限的组用最新报告替换旧的10月26日汇总引用；旧报告仍在证据索引中。
- macOS CAP-DECODE、REG-DEC、PERF-BASELINE 补充[路由修复后的AV1资格](../../docs/superpowers/reports/2026-11-03-macos-route-av1-qualification.md)，
  记录本机对应映像的两轮长播、公开file/HTTP播放和旧档位拒绝。其他设备、编码及
  完整性能基线仍开放。[40/40格式矩阵](../../docs/superpowers/reports/2026-11-03-macos-qualified-format-matrix.md)
  保留原构建身份，CAP-FORMAT仍待其他设备、最低系统和输出边界验收。
- macOS REG-AUDIO 补充已有独立PCM、公开音轨切换、扬声器/AirPods及
  [输出切换记录](../../docs/superpowers/reports/2026-11-03-macos-output-route.md)。切换恢复方式是
  旧会话明确报错后从失败位置显式重载；USB、中断、后台恢复及多播放器完整验收仍开放。

102行组级状态保持不变：实现为67项implemented、34项partial、1项unreviewed；
验收为70项not_run、30项external_missing、2项failed（Android/iOS CAP-FORMAT）。
这些是完整组的状态，不是尚未实现的功能数量或从未执行的测试数量。
没有新增完整验收声明；DRM、Dolby、设备/物理输出、性能目标及远程CI仍阻止发布就绪。

## P08 combined engineering and readiness entry

2026-11-11 构建门禁补验见 [CI 报告](../../docs/superpowers/reports/2026-11-11-ci-gates.md)：
FFmpeg 已接受 Xcode 27.2 新基线，本地独立重建和远端逐字节复现均通过；当前
远端四种 Apple 独立消费者、Android 消费者/JVM/API 36 通过。API 24 视频 load
仍报 decoder.unavailable；旧 Swift 测试兼容修复另行复验。RELEASE-CI 从 not_run
更新为 failed，组级计数为 69 not_run、30 external_missing、3 failed。
源码快照匹配，但没有将这些子项通过升级为完整组验收，releaseReady 仍为 false。

`YL_FLUTTER=/path/to/flutter sh tool/check_p08.sh --validate` runs all benchmark
Python tests, all example Dart unit tests, the threshold registry and the current
release inventory. A successful diagnostic run explicitly does not admit a
release. `sh tool/check_p08.sh --require-ready` requires both the source-bound
performance registry and the full CAP/ERR/REG/consumer/CI inventory. Missing
qualified baselines exit 1; malformed evidence exits 2. Neither command publishes.
