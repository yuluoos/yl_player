# Android 停止播放后的线程退出顺序

基于 `3bdde7aa`，复查[16 KiB Release 播放记录](2026-12-18-android-release-pages.md)中向已退出线程发送消息的警告。历史范围见[本地验收记录](2026-10-28-remaining-local-acceptance.md)。

## 两条独立路径

1. Media3 1.11.0 的 `DefaultAnalyticsCollector.release()` 通过 Handler 投递清理任务。播放器在原生释放返回后立即调用 `quitSafely()`。队列仍会运行此前已到期的事件，但不再接受这些事件经 `ListenerSet` 发出的后续通知。现在只在原生释放得到确认、视图解绑后，在工作线程登记一次空闲回调。队列处理完当前事件及其后续通知才退出。通过 IO 调度器等待线程结束，然后完成释放。原生释放超时仍保留资源隔离。
2. 第一处调整后，普通 Handler 警告消失，仍有系统 `MediaCodec.postEventFromNative` 投递失败。警告集中在 MKV AV1 + Opus 候选会话放弃音频解码器时。检查本次使用的 Media3 AAR，异步适配器先关闭回调线程，随后才调用 `MediaCodec.release()`。Android API 36 的明文 `c2.android.opus.decoder` 改用 Media3 的同步缓冲接口，继续使用同一解码器。带 MediaCrypto 或 DRM 信息的流、其他组件和其他 API 级别沿用原路径。没有改变 AV1 准入策略。

## 可重复的退出测试

`YlMedia3WorkerInstrumentedTest` 在真实 HandlerThread 上将释放事件排入队列，在同一轮开始关闭。释放事件向队首投递监听器通知，监听器再投递完成事件。同时安排一个 60 秒后的过期任务。断言三个即时事件依次完成，过期任务不执行，线程在 5 秒内退出。

在 API 36 arm64-v8a 模拟器上，直接退出的对照版本三次均只收到 release，修复后三次均收到 release、listeners、complete 并退出。对照版本与修复版使用相同测试代码。

## Release 冷启动对照

使用本机 Flutter 3.50.0、JDK 17、Gradle 9.5.0、AGP 9.3.1 和调试密钥签名的混淆 Release 应用。模拟器为 API 36 Google APIs 16 KiB r07，构建 `BE2A.250530.026.F3/13894323`。每次先检查 `getconf PAGE_SIZE` 为 16384，独立安装，冷启动，核对设备 APK 摘要和 `pageSizeCompat=0`，卸载后再进行下一轮。

按应用 PID 统计 logcat 中的 `sending message to a Handler on a dead thread`，同一警告的异常堆栈首行不重复计数。基线取上轮同一系统镜像的记录。仅修改工作线程退出顺序时，重复 6 次原来的四段素材。最终版在每次末尾追加仓库内的 `mkv-avc-opus.mkv`。这两轮均在应用报告结束后额外采集 1 秒日志和一次线程列表。

| 版本 | 冷启动次数 | 普通 Handler 警告 | MediaCodec 回调警告 |
| --- | ---: | ---: | ---: |
| 上轮 Flutter 3.44.0 | 3 | 8 | 3 |
| 上轮 Flutter 3.50.0 | 3 | 17 | 4 |
| 仅调整工作线程退出 | 6 | 0 | 7 |
| 最终版 | 6 | 0 | 0 |

最终版 APK 的 SHA-256 为 `4e15bc199c692580c7b01fba12049765f3df6d11c4663f8ded51da1c126562bc`。R8、JNI、ZIP 以及 9 个 ELF 共享库的 16 KiB 校验通过。仅调整线程退出顺序的对照包 SHA-256 为 `ce3d86633f13ddbaaf05b4de8d0c24a1ff5463ef5b7905c78cd93575bce666ff`。

下表是最终版在暂停、定位到 2000 ms 并恢复播放后的媒体位置，单位为 ms。各列用同一控制器依次播放，验证首帧、音轨、进度和停止后清空状态。AVI 走 managedFallback，其他播放成功的文件走 Media3。

| 冷启动 | MKV AVC + AAC | AVI AVC + MP3 | MKV AV1 + Opus | 再载 MKV AVC + AAC | MKV AVC + Opus |
| --- | ---: | ---: | --- | ---: | ---: |
| 1 | 2793 | 2661 | 拒绝 | 2607 | 2633 |
| 2 | 2964 | 2783 | 拒绝 | 2802 | 2858 |
| 3 | 2725 | 2613 | 拒绝 | 2689 | 2828 |
| 4 | 2823 | 2617 | 拒绝 | 2841 | 2660 |
| 5 | 2751 | 2842 | 拒绝 | 2797 | 2670 |
| 6 | 2817 | 2786 | 拒绝 | 2618 | 2691 |

24 次播放通过，6 次 AV1 加载仍返回 `decoder.unavailable`。每轮应用都记录一次失败。模拟器不满足 AV1 软解固件和系统模块的准入要求。拒绝后同一控制器均能重播 AVC。

六轮结束 1 秒后均未见 `yl-media3-` 工作线程或 ExoPlayer 播放线程。另做一次冷启动，在结束后第 1 秒和第 16 秒核对线程列表，保留了同一条 `ExoPlayer:Backg` 线程。Media3 1.11.0 的 `BackgroundExecutor.get()` 使用静态单例，线程名称与该前缀一致。未尝试从单个播放器关闭进程共享执行器。此轮未观察到向已退出线程投递消息的警告，未计入上表。

## 回归和范围

- 最终版执行 Android 插件的 `:yl_player_android:testDebugUnitTest`，88 个测试类共 689 项通过，零失败、零跳过。包括同步缓冲策略边界、超时隔离及释放确认。
- 第一次未启动 MediaMTX 时跳过 3 项独立 RTMP 测试。补测最初使用加速循环的低码率样本，持续传输未在 45 秒内达到 8 MiB。后来使用约 5 Mbps 的本地生成视频作为 burst 源，未改变断言。完整回归中 13.661 秒收到 8391636 字节 FLV，累计确认 7500000 字节，覆盖三个协商窗口。服务只在本机回环接口上运行。
- 最终测试包重跑线程退出用例及 DASH 前后台恢复、音轨保持与重复释放用例，2 项通过。
- 本轮验证限于模拟器、静音播放和本机工具链。未验收实际听感、长期播放功耗、其他厂商系统或完整远端 CI。仅补充历史证据，未更新验收基线。
