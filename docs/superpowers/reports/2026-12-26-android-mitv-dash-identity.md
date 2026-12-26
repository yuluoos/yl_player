# Android 小米电视 DASH 同分辨率跨段选档

2026-12-26，MiTV-MTTP0，Android 9 / API 28，固件 2872，armeabi-v7a Release。Android 源码基线 `2f196a3b`。本轮补测 [CAP-ABR 与 PD-01](../specs/2026-09-20-playback-expansion-requirements.md) 的同 ID、同分辨率跨编码与码率变化。**两场通过，一场探针断言失败。Android 仍缺 12 组首次完整验收。** 未改播放器生产代码或发布标准。

[结果](evidence/2026-12-26-android-mitv-dash-identity/results.json) · [原始事件、请求与清理记录](evidence/2026-12-26-android-mitv-dash-identity/observations.jsonl.gz) · [离线验证](evidence/2026-12-26-android-mitv-dash-identity/verify.py) · [上轮码率振荡](2026-12-26-android-mitv-abr-oscillation.md)

## 电视实测

四段各 4 秒，视频 Representation ID 均为 0，每段只有一档。独立解码计数均为 640×360、24 fps、96 帧。视频上限 640×360、700 kbps，音频为静音 AAC。使用同一原生 DEX 的三个独立构建，应用内静音、托管 HTTP、本机回环。应用安装前和卸载后均不存在，三次均清理本轮端口转发。未重测[原有梯度](2026-12-26-android-mitv-ladder.md)、[真实网络切换](2026-12-26-android-mitv-abr-handoff.md)或已通过的弱网轨迹。

[连续播放](evidence/2026-12-26-android-mitv-dash-identity/base.dart.template)通过。下表时间为首次采到目标轨道的媒体位置。画面计数取各段内 300 至 3800 毫秒左闭右开区间，要求视频宽 640、音轨选中，统计 PixelCopy 48×48 画面哈希。计数用于确认画面变化，不能推导实际帧率。

| 位置 ms | 编码与码率 kbps | 选档和操作 | 不同画面数 |
|---:|---|---|---:|
| 0 | AVC 700 | 用户固定 | 24 |
| 4581 | HEVC 700 | 编码变化，自动回退，5414 ms 手动固定新档 | 23 |
| 8017 | HEVC 520 | 仅码率变化，再次自动回退 | 25 |
| 12285 | AVC 700 | 原档重现，保持自动 | 23 |

两次回退原因均为 `trackUnavailable`。4581 和 8406 ms 提交过期 ID 均返回 `source.missing`，选择状态未变。首个边界在 4171 ms 仍显示上一次已确认的 AVC 固定轨，画面尺寸暂空。按[轨道发布约定](../specs/2026-09-24-fixed-video-selection-design.md)，暂空不能确认缺档。保留该样本，无法从采样推断逐帧切换时刻。到达 16000 ms 片尾，45 个请求完整交付，无重试，**两次再缓冲共 58 ms**。本次判断选档正确性，没有认定无停顿或定位缓冲成因。

[暂停往返](evidence/2026-12-26-android-mitv-dash-identity/seek.dart.template)保留为失败。6100 ms 与 1250 ms 分别显示 HEVC、AVC，均保持暂停并退回自动。探针额外要求返回原段时复用已失效的公开 ID，触发 `return-id`，后续步骤未执行。[YlDashVideoCatalog](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlVideoSelectionPolicy.kt) 仅在相邻发布的轨道表中延续唯一且未变的档位 ID。曾经消失的档位重新出现时，应用应读取新 ID。保留原判定及 32 条请求。

[暂停直跳与旧 ID 拒绝](evidence/2026-12-26-android-mitv-dash-identity/skip.dart.template)通过。单独执行未覆盖的跳转和过期命令，48 个请求完整交付。

- 固定首段 AVC，直接跳过两段 HEVC 到 14900 ms。目标档位相同，固定模式和原 ID 都保留。
- 回跳到 9500 ms 的 HEVC 520，切回自动。再回到 1350 ms 的 AVC 700，保持自动，原 ID 已失效。提交原 ID 返回 `source.missing`，选择未变。使用当前 ID 可重新固定。
- 三处均停在目标位置，保持同一会话与暂停。各处末三次有效画面特征稳定，三处互不相同。早期尺寸暂空和空画面采样均已保留。未测物理屏幕逐帧内容或 HDR 转换。

## 复核

仓库根目录运行 `python3 -B docs/superpowers/reports/evidence/2026-12-26-android-mitv-dash-identity/verify.py`。验证器重算三场记录，检查清单、样片哈希、请求、选择原因、暂停画面和前序证据，保留一次失败。另用六份内存中篡改的事件检查错误选档、错误码率、过期 ID 复活、固定丢失和空画面，全部被拒绝。

如需复现，使用 [fixture.py](evidence/2026-12-26-android-mitv-dash-identity/fixture.py) 加一个不存在的输出目录生成合成媒体，依赖 FFmpeg、libx264、libx265。原始[清单](evidence/2026-12-26-android-mitv-dash-identity/manifest.mpd)、[文件摘要](evidence/2026-12-26-android-mitv-dash-identity/media.sha256)和 [ffprobe 输出](evidence/2026-12-26-android-mitv-dash-identity/probe.json)供比对。使用[独立宿主](evidence/2026-12-26-android-mitv-dash-identity/MainActivity.kt.template)和对应的 Dart 入口构建 android-arm Release。通过 [network_profile.py](../../../tool/playback_network/network_profile.py) 加载 [cold-wide-v1](../../../tool/playback_network/android_startup_profiles.json)，开启 strong ETag 和首次 GET 计时，ADB reverse 同端口，传入 profile 参数 `abr-dash-<端口>-codec`，采集 YL_PROFILE 与请求日志。

## 12 组首次验收的剩余条件

按[台账](../../../tool/release_readiness/inventory.json)核对，5 组尚未整组执行，7 组缺外部条件。另有 21 组 Android 旧证据对应源码发生变化，单独列为 `source_changed`。下列条件用于安排下一次测试，单台 API 28 电视无法补齐任何一整组。

| 组 | 尚需的设备、输入或测量 |
|---|---|
| CAP-ABR | 其他设备档位。优先在 OPPO CPH2065 上只补[现有六场失败](2026-12-25-android-abr-delivery.md)，HLS 与 DASH 各跑 drain、recover、period 的限档恢复。 |
| CAP-DECODE | 其他固件和具备温控观测能力的软解设备。 |
| CAP-FORMAT | 其他设备档位和物理音画输出、路由验证。 |
| CAP-LIVE | 冻结延迟与流畅性目标，可信源时钟与物理光学测量。 |
| CAP-DRM、ERR-07、REG-DIAG | [合格安全解码器](2026-12-26-android-mitv-drm-admission.md)、获准保护媒体和可控许可证服务。覆盖拒绝、过期、超时、轮换并关联脱敏诊断。 |
| CAP-SUB、REG-VIEW | 受保护 HDR 字幕、物理同步与外接显示重建。 |
| CAP-DV-MAP、CAP-DV-OUT | 独立参考帧及容差、指定的 Dolby Vision 解码与物理显示链。 |
| REG-OS | API 24 真机及九个正向视频场景。 |

上轮报告 SHA-256 为 `5a04095febfc7c862da62a5a2d728c259753550007e4406cbda1858cb3e59c8b`。本轮 results.json SHA-256 为 `a12e027bb4eb91e1af62e2b5c9d42b49c469b77acbad87a77033e19feb9ffea0`。
