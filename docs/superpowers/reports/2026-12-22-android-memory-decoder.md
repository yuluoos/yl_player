# Android 内存降档恢复和解码器验收

2026-12-22，OPPO CPH2065，Android 12 / API 31，arm64-v8a。基线 `336e2824`，工作区产品清单 `ddad533a`。
[测量与测试回执](evidence/2026-12-22-android-memory-decoder/results.json) · [变更影响复核](evidence/2026-12-22-android-memory-decoder/source-review.json)

## 内存恢复后仍停在最低画质

Media3 原先把内存降档与解码、持续丢帧共用一个码率上限。回前台只恢复了缓冲分配预算。只要当前源继续播放，选轨器就可能一直排除高档。

用回环 DASH 双档片源和真实 Surface 出帧复现。调用播放器的低内存处理，再释放和重建视频输出。未耗尽系统内存。旧实现的 3 条原生用例中只有这条失败，到片尾 8000 ms 仍选中 350 kbps 的 320×180，700 kbps 的 640×360 不可选。修复后观察到 640 → 320 → 640，每阶段都等待新帧、实际尺寸和唯一选中轨一致。记录中的 22、131、195 ms 是媒体位置，不用于估算恢复延迟。

现在内存上限单独保存，恢复分配预算时撤销这一项，重新计算宿主、解码及再缓冲上限中的最小值。原有降档冷却、固定画质保护和设备上限保留。HLS 和 DASH 的 3 项新增回归在旧实现均失败，修改后相关 JVM 用例 478/478 通过。原生真机用例 5/5 通过。此轮 HLS 覆盖 JVM 逻辑，跨前后台的真机画质观测使用 DASH。CAP-ABR 仍需真实网络交接和更多设备档位验证。

## REG-DEC 强制硬解

- 在强制硬解下核对解码器名称、MIME、系统硬件加速和非纯软件标志，同时核对新输出。DASH 首段为红色 AVC，跨段为黄色 HEVC，前台重建仍为 HEVC，回跳 AVC 后再次跨到 HEVC。对应 `c2.mtk.avc.decoder` 和 `c2.mtk.hevc.decoder`。释放期间身份清空，模式为 unknown。
- 原生 AVI 回退引擎依次验证原实例、候选和回滚后的新帧与 AVC 硬解身份。另测准备阶段不提前声明解码器。这里用受控交接触发回滚。
- Flutter Debug 公开接口 3/3 通过。强制 AV1 硬解被拒，不支持的 AVC High 4:4:4 和 AV1 Professional 替换分别返回命令级、不可重试的 `decoder.unavailable`，原 AVC 会话可继续定位和硬解。结合[荣耀 API 28 无法证明硬解时的拒绝](2026-12-21-android-avc-focus.md)，完成本组验收。

## ERR-08 软解预算

使用[独立入口](../../../packages/yl_player/example/tool/android_decoder_budget.dart)，在符合准入固件和 swcodec 372042380 的设备上运行 Android arm64 Release。未改准入名单、时钟或保护阈值。AV1 首帧由 `c2.android.av1-dav1d.decoder` 软解。之后在应用进程用一个 isolate 运行 3250 ms 的计算负载。用 `/proc/self/stat` 的用户态和内核态累计时间做交叉检查，设备每秒 100 tick。测量从加载前到收到错误，保护预算为 5 秒窗口内 3 秒进程 CPU。

| 轮次 | AV1 首帧 | 到错误的墙钟时间 | 进程 CPU | 新 AVC 会话定位后的播放位置 |
| --- | ---: | ---: | ---: | ---: |
| 1 | 412 ms | 2139 ms | 3450 ms | 1580 ms |
| 2 | 337 ms | 2073 ms | 3450 ms | 1559 ms |

两轮均只收到一次会话级、不可重试的 `resource.exhausted`，事件和状态的诊断编号一致，错误消息及编号不含样片路径。同一控制器新建 AVC 强制硬解会话，看到首帧、定位后继续播放并正常停止。两轮前后系统热状态均为 0。以上是人为增加进程负载的保护测试，不能据此推算 AV1 自身耗电、外部解码服务 CPU 或持续性能。结合强制硬解不可用测试及固定档位保护回归，完成 ERR-08。REG-DIAG 仍需授权 DRM 错误链路。

## 构建与复核范围

仅使用本地样片和回环服务，应用内静音。独立包安装前后均不存在，保留原有测试包。临时构建副本使用独立包名，公开接口用例仅加入静音。Release 构建最初因调试用 integration_test 注册失败，随后只在临时示例移除该开发依赖，使用 `flutter build apk --release --target-platform android-arm64 -t tool/android_decoder_budget.dart --dart-define=YL_ANDROID_CLK_TCK=100`。本机 Flutter 离线解析变动 7 项依赖，未写回仓库。回执列出源码清单与副本差异和包哈希。产品 Kotlin 文件与修复后测试副本一致。

本轮新增两项 Android 验收，原 49 项按变更范围复核并校验历史证据，未全量重跑。102 项中通过 51 项，仍有 51 项阻止发布，其中 Android 剩 15 项。
