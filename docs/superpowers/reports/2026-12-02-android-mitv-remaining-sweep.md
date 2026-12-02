# 小米电视正式分发包补验

设备为 MiTV-MTTP0，Android 9 / API 28，支持 armeabi-v7a。TVS 包名为 `com.example.tvs`，版本为 1.2.9（1002）。本轮按安装包摘要区分每次观测，保留修复前的失败对照。以下范围按 12 月 2 日开始补验时尚未完成的 22 个 Android 组核对。[组级台账](../../../tool/release_readiness/inventory.json)

| Android 项 | 本机观测 | 整组尚需的证据 |
| --- | --- | --- |
| CAP-DASH、CAP-PERIOD | 普通订阅按原始地址读取 MPD，SegmentList / SegmentBase 验证字节范围；AVC 到 HEVC、轨道增减、时间偏移和段间隙分别记录。80 秒点播在同一会话向前和向后拖动后均显示目标段，随后连续跨段。 | 其余设备与流组合。分段请求与画面色标不能测出扬声器同步误差。 |
| CAP-ABR | 正式普通订阅播放第二段缺高档的清单并请求可用分片。此前小米电视公开播放器入口已测固定档缺失、回退原因和弱网恢复。 | 其他设备配置、带宽和动态范围组合。普通订阅本轮没有主动固定档位。 |
| CAP-FORMAT | 正式点播打开自有双 AAC 的 Matroska；截断 MP4 的屏幕错误与同进程编号吻合。补入选轨入口后，遥控方向键完成主音轨 → 解说 → 主音轨，菜单勾选、采样率、声道掩码和播放进度均已核对。[双音轨实机回执](evidence/2026-12-02-android-mitv-audio-tracks/receipt.json) | 其他设备与格式组合、外部音频路由。 |
| CAP-LIVE | 同源 HLS、HTTP-FLV、RTMP 的两种模式均取得 6 个递增的源帧号，保留 ADB 抓屏前后的时间上下界。 | 源至物理屏幕的光学时钟、冻结目标和正式性能采样。 |
| CAP-RTMP | 先前已测时间戳回退、回绕、重连与停止。本轮额外发送含 hvc1 的增强视频以及独立 AAC 音频。增强视频收到格式不支持；纯音频在 Play.Start 后约 10 秒结束，界面显示 RTMP 连接建立失败。 | 代表性业务订阅与其他设备。当前预置地址返回 HTML。电视缓存 20,994 个频道。从首屏滚到末尾共观察到 70 个分组标签，没有明确标注 RTMP 的分组，线路菜单只显示序号。原附件的哈希已知，仍缺文件正文。纯音频不在已准入组合中，现有提示未细分为音频独占。 |
| CAP-JS | 九个自有替代脚本均在独立正式包进程中完成 HLS 交接并显示标记。 | 九份哈希匹配的原件和对应真实源。 |
| CAP-SUB、REG-VIEW | 记录了内封 SRT、外挂 SRT / ASS / PGS、缺字库回退和异常后的画面。明文 10-bit HEVC、BT.2020、PQ 色条与 ASS 字形在系统合成截图中同时可见。 | 受保护 HDR、外接重建、实测亮度及物理同步。播放 PQ 时 SurfaceFlinger 仍报告 NATIVE / Default。 |
| ERR-10 | 原机缺文件选择器时 TVS 给出提示；通过自有样本选择器分别测文件读取、4 MiB 上限、ASS 格式、字体资源上限、PGS 对象缺失和恢复。另测播放途中损坏的 WebVTT 分片。 | 整组通过。[Android ERR-10 声明](evidence/2026-12-02-android-mitv-remaining-sweep/err10-acceptance.json) |
| REG-AUDIO | 点播前台、按 Home 两秒后及返回 TVS 时，同一进程的媒体 AudioTrack 均为 started；恢复画面上仍有字幕。内置路由的同一音频会话已验证 44.1 kHz 单声道与 48 kHz 双声道双向切换。 | 外接音频切换、物理扬声器输出。当前只枚举了 48 kHz 双声道内置扬声器。 |
| REG-DIAG | 关联编号已覆盖容器不支持、增强 RTMP、纯音频启动期限、DNS 与真实 500 等边界。 | 其余错误族、授权链路的诊断与脱敏。 |
| ERR-01 | 已验收 TVS 正式包添加和刷新 HTML 时的提示及缓存恢复。公开预置端点返回 HTML。另在 API 24 arm64 正式包复现两种提示与不同参考编号，冷启动保留 2 个频道，更换有效 M3U 后持久化 3 个频道。[arm64 分发包回执](evidence/2026-12-02-android-api24-arm64/tvs-distribution.json) | 其余消费端的分发包。 |
| CAP-DECODE、ERR-08、REG-DEC | 已有 API 28 缺正向硬解证据时拒绝强制硬解的实机记录。系统温度数组为空。 | 正向硬解分类、软解 CPU 超限及恢复需要 API 29+ 合格设备和可测温控。 |
| CAP-DRM、ERR-07 | 本机 API 28，低于内核的受保护播放准入下限。 | 授权媒体、许可证拒绝 / 超时 / 过期 / 轮换和合格的保护链。 |
| CAP-DV-MAP、CAP-DV-OUT、ERR-09 | 已核实本机显示能力报告。 | 有效 Dolby 原片、独立映射参考及容差、已指定的外接 DV 信号链。 |
| REG-OS | 32 位 API 28 低内存档已有实机记录。API 24 arm64 模拟器通过纯音频及严格硬解拒绝两项，正式 arm64 包也已验证安装、冷启动和订阅管理。[最低版本回执](evidence/2026-12-02-android-api24-arm64/receipt.json) | 具备合格 AVC 解码器的 API 24 真机仍需执行九项正向用例。 |

正式消费者门槛新增 TVS armv7 回执，仍需其余分发配置。性能门槛保留源时钟子样本。正式托管 CI 与发布门禁需绑定已审核源码，在电视上无法执行。

- [DASH 普通订阅与回归对照](evidence/2026-12-02-android-mitv-remaining-sweep/dash.json) · [点播双向拖动与跨段](evidence/2026-12-02-android-mitv-remaining-sweep/vod-dash.json)
- [三种协议的源帧与抓屏时间](evidence/2026-12-02-android-mitv-remaining-sweep/live-clock.json) · [RTMP 扩展与纯音频边界](evidence/2026-12-02-android-mitv-remaining-sweep/rtmp-profiles.json)
- [脚本消费链路](evidence/2026-12-02-android-mitv-remaining-sweep/script-handoff.json) · [设备与输入条件](evidence/2026-12-02-android-mitv-remaining-sweep/device-scope.json)
- [字幕、图形与音频状态](evidence/2026-12-02-android-mitv-remaining-sweep/subtitles.json) · [DNS 与真实 500 对照](evidence/2026-12-02-android-mitv-remaining-sweep/network-regression.json)

## 整体未完成项

| 范围 | 通过 / 总数 | 未完成组 |
| --- | ---: | --- |
| Android | 12 / 33 | 上表中除 ERR-10 外的 21 组。能力项 12 组，错误项 4 组（ERR-01、07、08、09），回归项 5 组（REG-AUDIO、DEC、DIAG、OS、VIEW）。 |
| iOS | 7 / 33 | 12 个 CAP 组，ERR-01、02、03、04、05、07、09、10、11、12，REG-AUDIO、DIAG、OS、VIEW。 |
| macOS | 7 / 33 | 与 iOS 相同的 26 组，须在 macOS 单独验收。 |
| 跨平台 | 0 / 3 | PERF-BASELINE 正式性能基线、RELEASE-CONSUMERS 消费端分发包矩阵、RELEASE-CI 托管发布流水线。 |

全表 102 项，已通过 26 项，43 项未完成整组执行，33 项缺外部条件。各平台分别计数。Android 的格式与恢复边界、轨道与字幕、请求预算及消费端既有实机证据均保留。[格式与恢复](2026-11-22-android-mitv-format-recovery.md) · [轨道与字幕](2026-11-22-android-mitv-track-and-subtitle.md) · [请求预算与消费端](2026-11-22-android-mitv-request-budgets-and-consumer.md)

点播热切换到原订阅时，TVS 报告“订阅引擎切换超时，请重试”。通过临时同签名包推迟自动加载，在订阅管理页冷启动原订阅后，已装回本轮验收的正式 APK。重新进入正式包确认原点播订阅已选中、原直播源保留 20,994 个频道。测试订阅、五条测试历史、辅助选择器和本轮端口均已清理。[设备恢复回执](evidence/2026-12-02-android-mitv-remaining-sweep/cleanup.json)

随后在 TVS 修复了热切换等待时间和旧订阅监听端口的释放。小米电视正式 armv7 包已完成两种订阅的往返复验。[点播热切换复验回执](evidence/2026-12-02-android-mitv-vod-hot-switch/receipt.json)
