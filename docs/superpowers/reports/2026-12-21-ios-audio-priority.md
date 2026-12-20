# iPhone 16 线程优先级反转与音频重置复测

2026-12-21，iPhone 16，iOS 27.3，arm64，原生 XCTest Debug。基线提交 `7e4f2453`，本次产品源码清单 `fa676c81`。使用本地样片和回环 HTTP，保留线程性能检查器。最终回归和专项复测共用同一份原生构建，移除了仅供定位的镜像地址日志。

## 定位过程

[前一次真机报告](2026-12-20-iphone16-playback.md)中，34 条用例全部通过，20 条用例记录了 28 条优先级反转警告。其中 18 条发生在用户交互优先级，10 条发生在用户发起优先级。警告数取自 XCTest 结果摘要，测试树可能合并同一条用例的多次警告。

1. 用切源失败后重新激活的用例复现两条警告。对结果包里的调用栈按本次进程的镜像基址符号化。定位时从 `YlManagedPlaybackSession.seek` 进入音频重置，关闭时从 `YlApplePlayerHost.close` 进入音频释放。两条路径都在 `AVAudioPlayerNode.stop()` 等待默认优先级工作。仅交换引擎和播放器的停止顺序仍有两条警告。
2. 将节点停止移到默认优先级的串行队列，该用例复测警告降至零。34 条用例首轮复测剩一条警告。单独运行 FLV 五轮复现一次，调用栈为 `YlDemuxPipeline.readPacket` 经 FFmpeg 进入 `YlNetworkByteSource.read`，在 `YlByteRingBuffer.read` 等待供数。网络拆包任务继承了调用方的高优先级。
3. 离线渲染中向两个声道先后送入 +0.25 和 −0.25 的 PCM。仅重置播放节点时，重置后的前三个 1024 帧块仍在采样点读到旧值，第四块才读到新值。重置变速节点后，首块即包含新值，两个声道逐帧检查均未出现大于 0.01 的旧信号。离线测试使用渲染完成回调，实际播放完成和资源记账仍由原生播放用例验证。

[诊断记录](evidence/2026-12-21-ios-audio-priority/diagnosis.json)保留了对照、部分调用栈和采样点。历史 28 条警告未逐条符号化。

## 修改范围

- [音频输出](../../../packages/yl_player_apple/darwin/yl_player_apple/Sources/yl_player_apple/Shared/Audio/YlAudioRenderer.swift)在定位时先暂停，串行停止并清空播放与变速节点。连续重置可合并，排空期间不读旧时钟。立即重新配置、送入音频或起播时仍可能短暂等待前一轮重置。释放时先停引擎，再异步断开和移除节点。保留原有播放代次和资源回收检查。
- [网络拆包](../../../packages/yl_player_apple/darwin/yl_player_apple/Sources/yl_player_apple/Shared/FFmpeg/YlDemuxPipeline.swift)对 iOS 的 `.network` 任务显式使用默认优先级，与托管 HTTP 供数匹配。延迟、串行顺序、取消、重试和缓冲预算不变。本地文件、独立 HLS 和 RTMP 路径仍用原调度。
- [新增原生测试](../../../packages/yl_player/example/ios/RunnerTests/YlAudioRendererTests.swift)覆盖连续重置、立即复用、旧采样隔离、重复释放、渲染回调和节点移除。同步示例测试来源，iOS 清单共 914 条，macOS 仍为 968 条。清单总数不代表本次运行数。

## 复测结果

| 范围 | 通过 | 跳过 | 运行时警告 |
| --- | ---: | ---: | ---: |
| [切源恢复、FLV、离线音频各 5 轮](evidence/2026-12-21-ios-audio-priority/repeat.json) | 15/15 | 0 | 0 |
| [真机固定清单](evidence/2026-12-21-ios-audio-priority/physical.json) | 34/34 | 0 | 0 |
| [音频、会话、拆包、取消与缓冲](evidence/2026-12-21-ios-audio-priority/focused.json) | 119/119 | 0 | 0 |

各组有重叠。固定清单按 [iosNativePhysical](../../../tool/ci_playback/cases.json) 核对用例身份。警告只统计这些运行的 XCTest 运行时记录，不含构建诊断。

五组 DASH 素材各跑三轮，[音画观测汇总](evidence/2026-12-21-ios-audio-priority/joint-summary.json)共 1,548 对，未缺失音频配对。最大绝对偏差 43.765 毫秒，跨段额外间隙最大 148.278 毫秒，其中 1 对超出既有的 30 毫秒上限，间隙仍在 700 毫秒以内。释放后受管缓冲记账均为零。

超限发生在 manifest 第一轮、第 3 秒，早于 4 秒的跨段点。该帧与上一帧观测间隔 81.733 毫秒，下一帧绝对偏差 16.115 毫秒。测试由主线程定时触发显示回调，目前无法仅从日志区分渲染延迟和采样延迟。

[相同构建追加复测](evidence/2026-12-21-ios-audio-priority/recheck-summary.json)又跑了 15 轮，1,548 对观测中有 0 对超出 30 毫秒，最大偏差 25.954 毫秒，跨段额外间隙最大 157.816 毫秒。保留首轮超限结论，CAP-PERIOD 继续待验。下面的命令复算首轮时会按原阈值返回失败，复测数据文件为 `recheck.jsonl`。

```sh
python3 -B tool/dash_timeline/joint_observations.py \
  docs/superpowers/reports/evidence/2026-12-21-ios-audio-priority/joint.jsonl \
  --platform ios --limits tool/dash_timeline/joint_acceptance.json \
  --output /tmp/yl-ios-audio-joint.json
```

## 发布范围

[源码差异复核](evidence/2026-12-21-ios-audio-priority/source-review.json)核对已有 46 行的验收记录和制品，保留原通过范围。未在本轮重跑其他平台全套测试。时钟配对与离线 PCM 不能证明物理扬声器或耳机上的实际延迟。REG-AUDIO 仍需真实路由切换、系统中断、后台和其他应用共存验证。iOS 仍有 16 行未完成，全平台仍有 56 行阻塞发布。
