# Android DASH 跨段杜比视界选档

2026-12-30，基于 `c012cf83`。本轮只检查未加密 DASH 的跨段选档和恢复。未重跑已通过的 HLS、Widevine、显示切换或播放用例。

## 触发条件和修复

之前只要视频轨缺少色彩传递函数，选档器就把它视为与所有已选格式兼容。下一段中未标记传递函数的高码率普通 HEVC 因而可以进入杜比视界候选集。即使码流明确声明了杜比 Profile，缺少传递函数也会丢失这一约束。到输出检查时再发现冲突，已经错过了选择同段兼容轨的机会。

[选档及解码输出策略](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlDashVideoFamilyPolicy.kt)现在分别保存杜比基础编码、Profile 和传递函数。普通视频与杜比视频分开选档。同基础编码、同 Profile 的不同级别可以切换。清单和解码器可以补充未知的传递函数，恢复旧状态不会清空已确认的值。没有兼容候选时沿用策略错误，未开放 Profile 7 或基础层降级。

## 新增验证

[单元测试](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlVideoSelectionPolicyTest.kt)仅执行名称以 `dashDolby` 开头的四个方法。修复前四项都失败，修复后全部通过。用例覆盖跨段预选、恢复时补充传递函数、确认色彩后的混档拒绝，以及普通视频尚未解码时的杜比隔离。模拟缺少传递函数的 Profile 8 切段时，旧版选择了高码率 Profile 5，修复后保留较低码率的 Profile 8。

### Pixel 6 Pro，Android 16

[真机用例](../../../packages/yl_player_android/android/src/androidTest/kotlin/dev/ylplayer/yl_player_android/YlDashDolbyInstrumentedTest.kt)在内存里解析两段各 4 秒的 MPD，使用项目的清单解析器和选档器。第一次测试错误地假设所有轨道都没有传递函数。实际 Media3 1.11.0 会为样片的 dvhe 和 dvh1 推断 PQ，测试据此改为逐轨核验解析结果。未改写解析产生的格式。

| 段 | 轨道 | 码率 | 传递函数 |
| --- | --- | ---: | --- |
| 1 | v1，dvhe.08.06 | 900 kbps | PQ |
| 2 | v2，dvhe.05.06 | 2400 kbps | PQ |
| 2 | v3，普通 HEVC | 3200 kbps | 未标明 |
| 2 | v4，dvh1.08.04 | 350 kbps | PQ |

真机测试线程补齐 Media3 空间音频初始化需要的 Looper 后，用例通过 1/1。选中 v1 → v4。测试端声明所有候选均可处理，避免硬件能力掩盖选档错误。仅验证真实清单解析与选档，未联网取片、申请许可、调用视频解码器或连接外部显示器。临时包已卸载。

## 发布状态

[用例结果与文件哈希](evidence/2026-12-30-android-dash-dolby/receipt.json)包含修复前后的单元测试断言、Pixel 用例和构建摘要。Release AAR 包含新的选档策略，不含真机测试类。Release Lint 为 0 错误、7 警告。独立测试包构建另有 Media3 参数构造器的弃用警告。

台账结构检查通过，严格发布检查退出 1。历史候选 `38babaf8` 仍为 Android 29/33，未迁移到新源码。本轮仅补充 CAP-DV-OUT 分项证据。真实杜比视界解码和显示链路、独立目标参考帧和容差、受保护的外接 HDCP 播放、具备 AVC 硬解能力的 API 24 真机仍待补齐。
