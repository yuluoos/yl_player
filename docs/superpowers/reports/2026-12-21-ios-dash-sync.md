# iPhone 16 DASH 音画同步复测

2026-12-21，在 iPhone 16、iOS 27.3 上运行 arm64 Debug XCTest。对照基线为 `7c019668`，修复后产品源码清单为 `173b9269`。修复前后均使用 [P01 协议](../../../tool/dash_timeline/joint_protocol.json)和[既有上限](../../../tool/dash_timeline/joint_acceptance.json)，音画绝对偏差不超过 30 毫秒，跨段额外间隙不超过 700 毫秒。

## 定位

[上轮完整回归](evidence/2026-12-21-ios-audio-priority/joint-summary.json)在 manifest 第一轮的第 3 秒出现 −43.765 毫秒偏差，随后重跑未复现。本轮在临时副本记录显示回调开始、选帧、画面发布前后和音频观测结束的时间。旧代码再次超限，位置变为同一轮的 5.916667 秒。两次都没有发生在第 4 秒的跨段点。上轮没有分段计时，无法逐项还原那次 43.765 毫秒。

- 本轮超限帧选中时已落后 21.811 毫秒，随后发布画面和读取中心像素用了 3.324 毫秒。原测试记录的偏差为 −30.958 毫秒。额外计时点在测试写入采样行之后，此时偏差为 −30.996 毫秒。
- 单独运行一次 manifest，分开计时画面发布后的音频读取和测试记录。190 个计时样本中，43 次主线程读取耗时至少 5 毫秒，最长 11.411 毫秒，记录本身最长 0.141 毫秒。详见[计时明细](evidence/2026-12-21-ios-dash-sync/diagnosis.json)。第一批计时仅列出偏差至少 16 毫秒或显示回调已耗时超过 10 毫秒的帧，细分计时取正时间戳的运行中音频样本。完整音画记录均未按偏差筛选。

[显示回调](../../../packages/yl_player_apple/darwin/yl_player_apple/Sources/yl_player_apple/Engines/DashProgram/YlDashProgramBackend.swift)在后台独立采样之外，每次刷新还同步调用一次原生音频输出，即便没有观测者也会执行。该调用会阻塞主线程，既会拖后本帧的观测时刻，也会占用下一次刷新的时间。iOS 现在仅在有观测者时读取[后台采样器](../../../packages/yl_player_apple/darwin/yl_player_apple/Sources/yl_player_apple/Shared/Clock/YlIsolatedAudioClock.swift)已接收的原始音频位置和主机时间，交给原测试在画面发布后按实际观测时间投影。仍然读取真实像素，未改显示间隔、选帧、时间投影公式及采样阈值。

[新增时钟回归测试](../../../packages/yl_player/example/ios/RunnerTests/YlMediaClockTests.swift)核对独立读取队列、代次隔离、失效和静音行为。原始音频时间和采样器接收时间均需满足既有的 100 毫秒新鲜度限制。该值只用于判定时钟样本有效性，音画偏差上限仍为 30 毫秒。

## 真机结果

| 运行 | 音画配对 | 最大绝对偏差 | 跨段额外间隙最大值 | 超限 |
| --- | ---: | ---: | ---: | ---: |
| [修复前诊断](evidence/2026-12-21-ios-dash-sync/before-summary.json) | 1,548 | 30.958 ms | 181.636 ms | 1 |
| [修复后专项](evidence/2026-12-21-ios-dash-sync/after-summary.json) | 1,548 | 15.435 ms | 192.315 ms | 0 |
| [修复后完整回归](evidence/2026-12-21-ios-dash-sync/physical-summary.json) | 1,548 | 15.062 ms | 192.394 ms | 0 |

每批均为五组素材各三轮。修复后的[专项 7 条](evidence/2026-12-21-ios-dash-sync/after-cases.json)和[固定真机清单 34 条](evidence/2026-12-21-ios-dash-sync/physical-cases.json)共用同一份构建，均通过，无跳过或运行时警告。联合观测用例在两组中各执行一次。两批均已移除临时计时，测试源码与仓库的 DASH 观测用例相同。

[逐帧核对](evidence/2026-12-21-ios-dash-sync/comparison.json)显示，各批素材、轮次、播放代次和视频时间戳序列与上轮完整回归一致，未缺少配对。原第 3 秒的偏差在两批修复后测试中分别为 −12.694 和 −6.933 毫秒。每轮关闭后受管缓冲记账归零。另用 ffprobe 核对 8 个分片中 284 个包的原始时间戳和时长，均一致。

在仓库根目录运行以下命令可复算修复后的两批结果。将输入文件替换为 `before.jsonl` 可以重现修复前的超限判定。

```sh
for batch in after physical; do
  python3 -B tool/dash_timeline/joint_observations.py \
    "docs/superpowers/reports/evidence/2026-12-21-ios-dash-sync/$batch.jsonl" \
    --platform ios --limits tool/dash_timeline/joint_acceptance.json \
    --output "/tmp/yl-dash-sync-$batch.json"
done
```

## 发布范围

两批结果覆盖短时、本地 HTTP 样片的原生输出。未测量物理屏幕与扬声器的时间差，也未覆盖最低系统、其他设备、长播和弱网自适应。CAP-PERIOD 和 CAP-DASH 仍待整组验收。[源码复核](evidence/2026-12-21-ios-dash-sync/source-review.json)沿用 46 行已核验证据，本轮未重跑其他平台的完整套件。iOS 仍有 16 行未完成。
