# iPhone 16 播放回归，2026-12-20

在有线连接的 iPhone 16（iOS 27.3）上使用 Xcode 27.3（27C47）、Flutter 3.50.0 和本机开发签名。产品基线为 `6c1995b8`，发布台账源码摘要前缀为 `84ab7a0c`。在隔离副本中离线解析依赖，根锁文件和四份分析配置的差异摘要见[原生回执](evidence/2026-12-20-iphone16-playback/native.json)。未改动仓库签名或锁文件。样片来自仓库，网络场景使用回环服务。

## 原生输出

用 `tool/ci_playback_shards.py` 验证物理目标并执行 `ios-native physical`，核对 XCTest 身份与[真机清单](../../../tool/ci_playback/cases.json)。34 项均通过，无跳过。覆盖解码像素与 PCM、音轨切换、多 Period、切源失败恢复和 FLV 断流重连。结果包另有 28 条高优先级线程等待默认优先级线程的运行时警告，尚未完成性能归因。

[联合观测](evidence/2026-12-20-iphone16-playback/joint.jsonl)取自上述测试中的原生基线用例，同一次运行的重复日志只记一次。五组素材各三轮，合计 1,548 对已发布视频帧与音频渲染节点时间，缺配 0。最大绝对偏差 25.990 ms，跨段额外间隙最大 301.502 ms，均在冻结的 30 ms 和 700 ms 限制内。播放器记账峰值 20,959,532 字节，各轮释放后归零。该数据只测内部输出及记账，无法证明屏幕扫描、实际扬声器时钟或进程常驻内存。

可从仓库根目录复算。

```sh
python3 -B tool/dash_timeline/joint_observations.py \
  docs/superpowers/reports/evidence/2026-12-20-iphone16-playback/joint.jsonl \
  --output /tmp/yl-iphone16-joint.json \
  --limits tool/dash_timeline/joint_acceptance.json --platform ios
```

## Release 播放

标准 Flutter Debug 真机任务在发现 Dart VM Service 前超时，没有运行用例。改用本地签名 Release 示例与 `xcrun devicectl device process launch --console`，通过标准输出读取集成测试绑定的最终结果。逐项比对开始、结束和唯一结果名称，保留各构建的 App.framework 可执行文件摘要和[逐项结果](evidence/2026-12-20-iphone16-playback/release.json)。本轮不能替代标准 Debug 分片或托管 CI。

- 开启 `YL_CI_REQUIRE_HARDWARE=true`，合并三个入口。对照清单的 25 项真机用例全部成功。还执行了 3 项 HLS 凭据传递检查和 2 项双播放器音频策略检查，共 30 项。额外结果单列，不计入真机清单。
- [独立字幕恢复入口](../../../packages/yl_player/example/tool/dash_subtitle_recovery.dart)改用标准输出并主动刷新，使 iOS Release 可回收检查点。614、2545、3560、4583、5567、7536 ms 六处的当前帧状态和标签均符合预期。损坏字幕产生两次命令级 `subtitle.malformed`，原字幕按时消失，空档和坏段无字幕，后续恢复为 `P1 B`。这是独立检查，未累加到 XCTest 数量。

## DASH 失败复核

14 个入口首轮 51 条中通过 46 条。macOS Debug 对照复现同样的 5 条失败，均涉及旧断言。保留首轮记录，修改测试后在 macOS 和 iPhone 各重跑涉及的 3 个文件，共 6 条，含 1 条原已通过的相邻用例。两端复测均通过。按首轮加定向补验统计，51 条已覆盖，未将补验重复相加。

| 场景 | 首轮现象 | 复核和改动 |
| --- | --- | --- |
| 偏移，2 条 | 测试要求解析时拒绝，却请求了不存在的初始化文件 | 首段从第 99 个时钟刻度开始，跨度 40，覆盖偏移 100。新路径允许裁剪该段。现在同时检查对 `/init.m4s` 的请求、HTTP 404、旧会话存续、继续播放及自然结束。 |
| 末段时长推断，2 条 | 缺少终点的 `r="-1"` 得到 `container.dash_manifest_invalid` | 依据原生清单加载器的错误映射精确匹配该错误，继续要求零媒体请求及旧会话完成。 |
| 时间轴边界，1 条 | 第一份清单成功建立会话，旧断言要求七份均拒绝 | [时间轴说明](../../../tool/dash_timeline/README.md)保留了早期 HLS 路径的限制。七份原始素材都在 `dash_program_periods_test.dart` 通过正向播放。负向测试分别将首个分段时长改为零，逐一检查 `container.unsupported`、零媒体请求及原会话可恢复。 |

真机还覆盖跨段清晰度、固定选轨、运行时上限、同语言音轨、索引范围、AVC 与 HEVC 切换以及 VTT、TTML、WVTT 和 STPP 字幕。普通集成测试的镜像曾出现黑屏，独立播放时在 Device Hub 看到画面和 `P0 B`，连续刷新模式下看到红绿画面切换。镜像抽查只验证当时可见内容。

## 格式矩阵

[逐项回执](evidence/2026-12-20-iphone16-playback/formats.jsonl)来自 `format_matrix_test.dart`，使用 `YL_FORMAT_REQUIRE_SUPPORT=true`、`YL_FORMAT_VERIFY_PIXELS=false`，1 倍速。临时入口使用 `fullyLive` 刷新，播放器设置音量为零，逐行结果改写至标准输出。行内 `buildSha256` 未设置，构建标识另见 Release 回执中的 `appFrameworkSha256`。

| 输入 | 项数 | 结果 |
| --- | ---: | --- |
| 有效必测 | 65 | 全部完成首帧、音轨选择、三次定位、自然结束及释放。含 20 份本地、20 份 HTTP 和 25 份改名、错扩展名或无扩展名输入。 |
| 截断 MP4 | 5 | 全部在首帧前按预期失败并释放。 |
| MPEG-2 诊断 | 3 | 均在加载时报 `decoder.unsupported`，未计入必测播放成功数。 |

AV1/Opus MKV 的本地、HTTP 和改名文件均报告硬件解码。格式矩阵只确认播放状态与生命周期，未逐项采集合成画面、PCM 或物理播放时钟。

## 发布范围

补充 iOS 证据，保留[历史本地验收](2026-10-28-remaining-local-acceptance.md)。未变更播放器产品源码或整组验收结论。全局 45/102 行通过，iOS 16/33 行通过。最低系统和其他设备、长播及热预算、真实音频路由与中断、受保护或 HDR 外接输出、授权 DRM、代表性直播及受信 RTMPS 等仍需独立验收。
