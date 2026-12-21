# Android 缓冲上限与会话恢复复测

2026-12-21，在荣耀 STF-AL00（Android 9、API 28、arm64）上复核 REG-BUF。产品源码清单为 `173b9269`。使用独立 Flutter Debug 应用、应用内静音、本机 HTTP 服务和仓库自有素材。两次安装均核对了手机与本机构建的 APK 摘要，结束后确认已卸载。[设备、分配器与测试回执](evidence/2026-12-21-android-buffer/results.json)

## 结果

首轮 4 条中 3 条通过。原 160×90、60 fps、带 B 帧的 AVC 样片在准备阶段返回 `decoder.unavailable`，设备日志显示 `OMX.hisi.video.decoder.avc` 对 160×90 报告 `NoSupport [sizeAndRate.support]`。尚未执行候选源的缓冲断言。该样片在此机型的播放限制仍然存在。

第二轮 6 条全部通过，继续使用相同的候选请求、会话和进度断言。

| 场景 | 验证结果 |
| --- | --- |
| 当前视频与候选加载 | 显式硬上限在候选请求前被拒绝。普通加载中，候选前缀分配 327,680 字节，接管后旧会话失效。各采样值均未超过本机 48 MiB 的 Media3 分配目标。 |
| AVC 重排 | 仓库 320×180、24 fps 和临时 320×180、60 fps 组均含 B 帧。评估与加载都拒绝不支持的硬上限，候选请求均为 0。原会话定位至 8 秒后分别前进到 8.558 和 8.651 秒，保持原会话标识。 |
| 断流与定位 | 第 263,069 字节处断开，下一请求从该位置续传一次，携带原校验标记并收到 HTTP 206。定位后播放至 14.733 秒。恢复和定位后的分配量分别为 5,373,952 和 3,014,656 字节。 |
| 双播放器 | 两个会话均可起播，停止其一后另一个仍可定位并继续，重开取得新会话。五阶段中进程可见的 AVC 解码器数为 0、1、1、1、0。仅证明交接与最终归还，未证明两路同时硬解。 |
| 字幕 | 超大 PGS 画布被拒绝，原视频继续播放。另在本机单测验证文本字幕的累计字节及条目上限，脚本堆超限按独立错误处理。 |

Android 对无法执行的 `buffer.bounded` 明确拒绝。分配器数据来自 Debug 观测，公开的 `managedBufferedBytes` 仍为空。采样值不能证明进程峰值或强制内存上限，脚本堆和字幕缓存也不计入其中。

## 复验方式

- [缓冲集成测试](../../../packages/yl_player/example/integration_test/android_budget_and_diagnostics_test.dart)保留原小尺寸用例，新增使用 `format_matrix/continuous-avc-aac.mkv` 的独立用例。两者共用同一套断言。另执行[双播放器测试](../../../packages/yl_player/example/integration_test/android_overlapping_release_test.dart)。
- 在临时副本中设置独立应用 ID，首次播放前调用 `controller.setVolume(0)`。首轮选择候选、160×90、续传和双播放器。第二轮选择候选、两个 320×180 用例、续传、PGS 和双播放器。60 fps 对照只在临时工程注册，使用以下命令在示例素材目录生成，加入临时资源清单后传给 `verifyReorderedBufferRejection`。重编码同时改变码流，未将其当作对原设备解码能力的证明。

```sh
ffmpeg -i long_60fps_h264_aac.mkv -vf scale=320:180 -c:v libx264 \
  -pix_fmt yuv420p -crf 24 -preset veryfast -bf 3 -c:a copy regbuf_320_60.mkv
```

- Flutter 3.50.0 离线解析时调整了临时锁文件中的 7 个依赖，并给 4 份分析配置添加目录排除规则。其余产品清单输入均与仓库一致。测试未改仓库依赖或播放器实现。
- JVM 首次使用 JDK 21，旧版 Byte Buddy 无法创建 Mockito 测试替身，8 条报错。切换到本地 JDK 17 后，准入、堆预算、负载控制、倍速和重试 5 类共 33 条通过，无跳过。Dart 格式检查和静态分析通过。

本次通过 Android REG-BUF。严格解码器分类和进程 CPU 超限恢复仍需符合条件的设备。原小尺寸素材的兼容性保留在 CAP-FORMAT 复核范围内。
