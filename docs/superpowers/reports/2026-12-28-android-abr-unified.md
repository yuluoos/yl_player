# Android CAP-ABR 统一发布源码复核

**2026-12-28，Android CAP-ABR 整组通过，Android 剩余 11 组。** 本轮仅复核源码和既有真机记录，没有安装应用、重播样片或重算验收阈值。通过范围是下列功能判据，不包括跨平台性能目标。

## 判定依据

[需求 REQ-05 和 CAP-ABR](../specs/2026-09-20-playback-expansion-requirements.md)对应[原候选声明](evidence/2026-12-28-android-pixel-hls-dolby/android-cap-abr.json)的 10 条检查和 75 个文件引用。保留修复前的失败记录。不同设备的记录来自各自修复版本，未声称所有场景都在同一个 APK 上执行。

| 验收范围 | 已核对的真机记录和源码边界 |
|---|---|
| 固定档、上限与缺档回退 | [小米电视档位矩阵](2026-12-26-android-mitv-ladder.md)与[真实网络交接](2026-12-26-android-mitv-abr-handoff.md)覆盖弱网保持固定档、上限内自动适应及缺档后保留独立约束。有线转 Wi-Fi 的 HLS 限档、反向的 DASH 固定档均未新增再缓冲。 |
| 跨段与设备能力 | [同尺寸不同编码与码率](2026-12-26-android-mitv-dash-identity.md)、[内存与解码能力](2026-12-22-android-memory-decoder.md)。复核 DASH 交接时的表示身份、固定档匹配和解码资格。设备协同加载名单不授予硬解能力。 |
| 弱网恢复 | [OPPO 双断网](2026-12-28-android-oppo-refill-tail.md)、[DASH 解除限档](2026-12-28-android-oppo-dash-handoff.md)、[深预读恢复](2026-12-28-android-oppo-dash-upgrade.md)和[HLS 省略重试参数时连续断网 8 秒](2026-12-28-android-oppo-hls-default-retry.md)。保留应用显式重试限制。 |
| 自动档振荡 | [受限档小米电视及预定规则](2026-12-26-android-mitv-abr-oscillation.md)、[OPPO](2026-12-28-android-oppo-abr-oscillation.md)、[标准档荣耀](2026-12-28-android-honor-abr.md)、[高性能档 Pixel](2026-12-28-android-pixel-abr.md)。短暂回升、短暂降速两条轨迹对照 HLS 与 DASH 请求、选中轨通知、可见画面，适用高 → 低 → 高与零再缓冲判据。 |
| 动态范围与 Dolby 配置 | [SDR 与 PQ](2026-12-28-android-pixel-abr.md)、[同 PQ 的直接及补充 Dolby 声明](2026-12-28-android-pixel-hls-dolby.md)。主清单在预读前过滤不兼容路径。后者不兼容请求从 1 次降到 0，选中轨不匹配从 68 条降到 0。原生清单记录覆盖同 Profile 不同 Level 及不兼容标记。 |

**限制**　Pixel 的 8 秒断网记录从等待 6,965 毫秒降至零，首次采到高清恢复的媒体位置从 19.958 秒推迟到 36.116 秒。媒体位置差不等于墙钟时延。同 PQ 负对照未播放真实 Dolby 码流。CAP-DV-MAP、CAP-DV-OUT、直播、其他固件及长期性能各自保留独立验收要求。

## 统一源码与历史声明

从 Git 提交 `6852b96c395a64f281df8f5ca8e3cf7b90a43d23` 单独导出产品目录及根依赖文件，使用原发布检查器生成清单。657 个路径和摘要与[候选源码](evidence/2026-12-28-android-pixel-hls-dolby/source.json)逐一一致，SHA-256 为 `9bc29e36e81ed7f0fc3c9f8beb23eb04a01b10b7aa03d8cdbe9be9b2847014a4`。相对旧冻结清单 `a1078e89`，新增 11 个、修改 51 个、删除 0 个文件，需求摘要不变。

[变更清单及逐组复核](evidence/2026-12-28-android-abr-unified/source-review.json)记录每份原声明的路径、摘要和影响判断。54 份既有声明的 5,234 个引用对应 1,684 个不同路径。新声明保留全部原判据和原始文件引用，追加本次复核摘要。Android CAP-ABR 原候选仍直接索引。因每行限 20 份、总索引限 1,000 份，[早期上限报告](2026-12-25-android-abr-caps.md)改由[整组声明](evidence/2026-12-28-android-abr-unified/acceptance/android-cap-abr.json)继续直接校验。

- Android 重点核对初始化请求的同源与取消、缓冲限制、重试预算、[受保护换源的同步拒绝](2026-12-26-android-mitv-drm-admission.md)及[软解预览](2026-12-26-android-mitv-software-preview.md)。RTMP 仍在 HTTP 配对加载前分流。共享层可选准入接口不要求原适配器新增实现。
- Apple 重点核对[DASH 读取范围](2026-12-26-apple-vod-followup.md)、[短时后台恢复](2026-12-28-apple-hls-reuse.md)、分片续传验证器、凭据和内存预留。仅保留原有通过范围。[iOS HLS 的重复传输及卡顿](2026-12-28-apple-hls-high.md)仍有记录，未将 Apple CAP-ABR 标为通过。复核不含提交之后的 Apple 修改。

## 离线核验

在含上述提交历史的仓库运行以下命令。第一条核对新旧声明、各行状态、候选与清单。第二条从归档观测核对最后一轮选档。最后一条检查实际工作区和发布条件。

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-28-android-abr-unified/verify.py
python3 -B docs/superpowers/reports/evidence/2026-12-28-android-pixel-hls-dolby/check_acceptance.py
python3 -B tool/release_readiness/check.py --require-ready
```

隔离源码与新台账匹配时，通过 55/102，20 项缺整组验收、27 项缺外部条件，严格检查退出 1。Android 通过 22/33，iOS 17/33，macOS 16/33，三个全局门槛仍未通过。工作区产品源码有差异时，检查器仍按 `source_changed` 阻塞全部 55 项，不能据此发布。
