# 小米电视 HLS、DASH 初始画质上限和真实网络交接

2026-12-26，MiTV-MTTP0，Android 9 / API 28，固件 2872，armeabi-v7a，基线 `b5625832`。修复明确限制宽高后仍下载并播放超限视频的问题。5 个原先失败的加载场景通过，另完成有线到 Wi-Fi 的 HLS 限档与 Wi-Fi 到有线的 DASH 固定档交接。两次切换都未新增再缓冲。

[构建、样片和复测结果](evidence/2026-12-26-android-mitv-abr-handoff/results.json) · [网络请求和播放采样](evidence/2026-12-26-android-mitv-abr-handoff/observations.json.gz)。结果文件 SHA-256 为 `8ae3038a58f8bc10fa861ae64b49abe177b80f7b5cc735a0ec1f629f3903d446`，内含采样文件摘要。

## 初始加载

[此前的限档测试](2026-12-26-android-mitv-ladder.md)在播放后改变上限。本轮在 load 时设置 320×180，选用[自有双档样片](../../../tool/playback_network/prepare_fixture.py)的第一个 4 秒 Period。低档声明 320×180，高档实际为 640×360。缺失尺寸用例只从高档移除 HLS 的 RESOLUTION 或 DASH Representation 的 width 和 height。单档用例移除低档，保留音轨。使用设备内回环，旧包安装时电视连 Wi-Fi，修复包安装时已接网线。核对两个 APK 内的 24 份清单和媒体文件，字节完全相同。

| 输入 | 修复前 | 修复后 | 高档视频分片 GET |
|---|---|---|---:|
| HLS 双档，高档缺尺寸 | 出画宽 640，同时标记两档 | 宽 320，唯一选中 414 kbps，进度 1,301 ms | 4 → 0 |
| HLS 单档，缺尺寸 | 出画宽 640 | policy.unsupported | 4 → 0 |
| HLS 单档，明确超限 | decoder.unavailable，主清单请求两次 | policy.unsupported，主清单请求一次 | 4 → 0 |
| DASH 双档，高档缺尺寸 | 出画宽 640 | 宽 320，唯一选中 350 kbps，进度 1,132 ms | 4 → 0 |
| DASH 单档，缺尺寸 | 出画宽 640 | policy.unsupported | 4 → 0 |

表中进度为收到首帧后等待 1,450 ms 的采样值。3 次拒绝都是不可重试的命令错误。单档 HLS 仍需读取子清单，未请求超限初始化段及媒体分片。

Media3 允许缺少尺寸或码率的轨道通过最大值检查。[选轨器](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlFixedVideoTrackSelector.kt)现在将应用明确指定的限制和设备、健康状态的内部限制分开，复用[运行时检查](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlVideoSelectionPolicy.kt)。在自动选轨和 DASH 后续 Period 预读前排除无法满足明确限制的候选，不改原始解码能力信息。当原本可解码的候选全部被上限排除，按策略冲突处理，避免回退到另一后端重新下载。未设置上限的字段可以未知。此检查依赖轨道元数据，未验证清单谎报较小尺寸的情况。

[新增 JVM 测试](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlVideoSelectionPolicyTest.kt)两项通过，检查初始筛选、清除上限、DASH 预读和固定档消失后继续遵守码率限制。未重跑已通过的画质用例。

## 真实网络交接

第三份独立 Release 包使用同一套修复代码。局域网服务提供 120 秒 30 个 Period 的自有样片，按客户端来源区分有线和 Wi-Fi。用户在 HLS 播放时拔线，在 DASH 播放时插回。应用读取系统默认网络，在约 300 ms 的间隔采集进度、会话、几何、选轨、缓冲计数和 48×48 PixelCopy 特征值。使用托管网络和低延迟缓冲，连接和读取期限分别为 4 秒和 6 秒，最多重试 5 次，退避上限 4 秒。该配置只用于本轮交接，生产默认值不变。

| 项目 | HLS 自动，上限 320×180 | DASH 首帧后固定 320×180 |
|---|---:|---:|
| 路由及视频分片请求数 | 有线 84 → Wi-Fi 19 | Wi-Fi 32 → 有线 15 |
| 路由及音频分片请求数 | 有线 104 → Wi-Fi 24 | Wi-Fi 36 → 有线 19 |
| 新路由首次采样的媒体位置 | 79,288 ms | 24,075 ms |
| 最后媒体位置 | 92,754 ms | 37,282 ms |
| 新路由不同画面特征数 | 38 | 45 |
| 会话、模式及唯一选中画宽一致 | 312/312 | 126/126 |
| 全程再缓冲 | 0 | 1 次，188 ms |
| 交接新增再缓冲 | 0 | 0 |

HLS 在位置 74,964–79,027 ms 有 14 次未报告默认网络，14 次画面特征均不同。DASH 首帧后提交固定档，第二次采样已记录 188 ms 等待，早于插线，此后计数和等待时间未增加。两场均在新路由上继续播放超过 13 秒后主动停止，未测到片尾。未发现高档媒体请求。两端时钟独立，未把分片请求间隔当作断网时长。全程应用内静音，未测物理扬声器和光学输出。

旧包卸载后原无线 ADB 地址失联，修复包在安装前中止过一次。确认新有线地址上的机型和固件后继续。测试结束后核对交接包摘要并卸载，三个临时包均已清理，局域网服务已关闭，网线已插回。

## 发布边界

CAP-ABR 已补齐上述两个方向的电视交接。未验证相反的协议方向或蜂窝网络。[荣耀自动选档](2026-12-21-android-dash-abr.md)、[OPPO 限档与固定](2026-12-25-android-abr-caps.md)和本机结果分开保留。[OPPO 极弱网六场](2026-12-25-android-abr-delivery.md)仍有中途停顿，需继续解决并按同条件验证。还需核对其他设备档位、按冻结的振荡判据验收自由升降档。限档和固定模式没有发生切换不能证明自动选档稳定。本轮不改冻结源码和整组通过声明，Android 仍有 12 组缺首次整组验收。
