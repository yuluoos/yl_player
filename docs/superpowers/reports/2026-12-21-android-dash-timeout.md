# 荣耀 DASH 断流恢复与读取超时

在荣耀 STF-AL00（Android 9，API 28）上使用独立 Flutter Debug 测试包，应用内静音，仅播放本地样片和回环服务。基线 `9fc39eb5`。本次补充 Android CAP-ABR 和 REG-DIAG 的证据，两组仍开放。

## 缺少强校验标记时的半包超时

[此前 OPPO 的记录](2026-12-15-android-cph2065.md)中，无 ETag 的分片中断后返回了笼统的 `network.failed`。本次将问题缩小到可复现的情况。在第二个 Period 的视频分片向客户端发送一半内容，不提供 ETag，保持连接 4 秒，超过 3 秒的读取期限。原版在荣耀和 JVM 上都丢失了具体原因。

`YlManagedHttpClient` 已将部分数据交给播放器，无法确认续传内容是否相同，因而拒绝继续拼接。抛出的协议异常丢弃了底层异常。修复后仍在调度重试前终止本次请求，保留原异常供现有错误分类器识别。没有调整请求预算、超时、续传条件或固定画质。

- [Android 原生回归](../../../packages/yl_player_android/android/src/test/kotlin/dev/ylplayer/yl_player_android/YlManagedRedirectInterceptorTest.kt)在旧版运行 24 项，只有新增用例失败。修复后七组相关测试共 68 项通过，无跳过。服务器没有 ETag 或只提供弱 ETag 时，均只收到一次请求，错误为读取超时。
- [Flutter 真机集成](../../../packages/yl_player/example/integration_test/android_dash_recovery_test.dart)旧版实际返回 `network.failed`。修复后收到 `network.read_timeout`，范围为当前会话，错误事件和状态中的诊断编号、分类、消息及可重试性一致。没有自动重开，也没有公开主机或原生超时异常名。手动重新加载同一地址后用新会话播完 8 秒。测试还覆盖 503、强 ETag 续传、ETag 改变、404、无效清单和索引定位。
- 增加事件检查时曾在收到状态后立即读取事件列表，独立的事件流当时尚未送达。改为分别等待并核对内容，单项和最终六项均通过。Dart 静态检查通过。

## 受控停供对照

在产品改动前，两个 120 秒、30 个 Period 的节目使用同一份清单和 [finite-read-rebuffer-v1](../../../tool/playback_network/profiles.json)。两轮均使用自动缓冲、强 ETag 和 USB 回环。从首个 GET 算起，10–15 秒和 50–75 秒均无正文交付。下表时间从 Flutter 开始加载算起，状态转换取事件时间，恢复播放取首次可见播放状态采样。

| 策略 | 开始缓冲 | 后续结果 | 第二次停供期间该分片的请求数 |
| --- | ---: | --- | ---: |
| 托管读取超时 4 秒 | 70.251 秒 | 72.851 秒报读取超时，停止于媒体位置 67.772 秒 | 4 |
| 平台默认 | 70.755 秒 | 75.899 秒观察到继续播放，同一会话到达 120 秒片尾 | 3 |

两轮请求的都是第 17 个 Period 的末个音轨分片。默认策略累计再缓冲 5.001 秒。服务端在停供结束后仍有写入记录，不能据此推断客户端已经接收。原有 `summarize_capture.py` 仅接受降档后恢复带宽的轨迹，本次按该配置的五个阶段分别核算请求和状态。通过的超时测试在原始记录中保留媒体失败结果。

## 证据与范围

- [结果、配置与对照记录](evidence/2026-12-21-android-dash-timeout/results.json)和[两轮原始请求与采样](evidence/2026-12-21-android-dash-timeout/observations.jsonl.gz)。网络测试在隔离副本增加静音调用，离线依赖锁和四份分析配置与仓库存在差异。首次 Flutter 自动清理使用了旧命名空间，随后已明确卸载本轮独立测试包。统一临时包名后各轮自动卸载，最终核对临时包和两轮端口映射均已清理。
- [源码复核](evidence/2026-12-21-android-dash-timeout/source-review.json)核对原有 49 项及重新执行的 DASH 测试。未验证 Wi-Fi 与蜂窝网络的真实交接、其他设备上的异常降档、授权 DRM 和生产准入软解的 CPU 超限。未使用正式签名宿主，未将受控停供认定为物理网络切换。Android 仍有 17 项未完成。
