# Android DASH 跨段与解码器恢复复测

2026-12-21，荣耀 STF-AL00，Android 9 / API 28，arm64。基线 `44881354`，修复后源码清单 `2af44703`。两批各 15 轮均通过[原定音画门槛](../../../tool/dash_timeline/joint_acceptance.json)。[构建、诊断、JVM 与真机回执](evidence/2026-12-21-android-dash-recovery/results.json)保留失败对照和中间结果。

## 真机发现

1. 进度 449 ms 时，实际输出是 320×180 的红色 AVC 画面，解码器却已显示 HEVC。两个渲染器共用初始化回调，下一段的预热覆盖了当前段的身份。现在所有解码器仍接受策略检查。允许预热的 DASH 会话按实际持有输出的渲染器、Period、画面尺寸和对应解码器一起更新，重置和回收时清除过期结果。
2. 单独禁用预热可以纠正名称，但跨编码偏差最大达到 483.3 ms。隔离计时显示旧 AVC 解码器从开始移交到释放完成耗时约 292–400 ms。同步分离画面后交给后台释放，跨段间隙恢复，但首帧最大偏差仍有 104.7 ms。延后同步初始化又在播放到 625 ms 时出现 94.1 ms 偏差。
3. 仅在 STF-AL00 API 28 的可预热明文 DASH 路径上，首个渲染器等待音频时钟启动。预热优先让出首帧，最多等待 250 ms，随后通过已有后台任务创建指定 HiSilicon AVC/HEVC 解码器。下一次分配和最后一次释放均须等待在途回收。旧 AVC 分离失败时走同步释放。未调整解码策略、测试门槛或播放器缓冲上限。

## 结果

每批包括普通双段、独立时间偏移、片尾裁剪、AVC 转 HEVC、分辨率变化各三轮。计量使用真实 SurfaceTexture 像素和 AudioTrack 消耗时钟，按原协议投影到画面释放时刻。下表取各批所有样本的绝对最大值。

| 批次 | 配对数 | 缺失 | 音画偏差上限 70 ms | 跨段额外间隙上限 100 ms |
| --- | ---: | ---: | ---: | ---: |
| [基线](evidence/2026-12-21-android-dash-recovery/before-summary.json) | 1464 | 0 | 299.151 ms | 331.674 ms |
| [修复后](evidence/2026-12-21-android-dash-recovery/after-summary.json) | 1519 | 0 | 44.911 ms | 73.948 ms |
| [同包复跑](evidence/2026-12-21-android-dash-recovery/repeat-summary.json) | 1522 | 0 | 41.862 ms | 73.614 ms |

两批和追加回归共三次走完 AVC 起播、前后台重建后跨入 HEVC、第二段再次释放和恢复、向前拖回 AVC、再次自然跨入 HEVC。每个检查点至少收到三帧新画面，采样颜色、宽度和解码器支持的 MIME 匹配。音轨选择保留。追加 13 项均通过，包含上述生命周期用例、暂停预览、队列有帧时暂停，以及 10 项双会话解码器交接与失败恢复。

JDK 17 完整 JVM 回归共 803 项，800 项通过，3 项需要独立 RTMP 服务。用仓库校验的 MediaMTX 在回环地址单独复跑提取器 4 项，含这 3 项，全部通过。首次隔离副本缺 FLV，补齐原样片后重跑。低码率循环推送未在 45 秒内传满 8 MiB，大流量用例改用 FFmpeg 生成的 5 Mbps 测试画面，13.4 秒通过，未更改断言。

## 复现和范围

在示例 Android 工程执行 `./gradlew --offline :yl_player_android:assembleDebugAndroidTest`。独立的测试 APK 通过 AndroidJUnitRunner 运行 `YlDashLifecycleInstrumentedTest` 和 `YlDashJointInstrumentedTest`。记录 P01_JOINT、P01_JOINT_ROW 和 P01_AV_EVENT 标签。用以下命令从仓库根目录复核最终两批，换成 before 可复现基线超限。

```sh
e=docs/superpowers/reports/evidence/2026-12-21-android-dash-recovery
for batch in after repeat; do
  python3 -B tool/dash_timeline/joint_observations.py "$e/$batch.txt" \
    --limits tool/dash_timeline/joint_acceptance.json --platform android \
    --output "build/$batch-summary.json"
done
```

本次用独立 Debug 原生测试包、本地样片和回环 HTTP 服务，全程应用内静音。基线仅在隔离工程加入静音设置。Flutter 离线解析在临时工程中调整 7 个依赖和 4 份分析配置。最终 Android 源码与工作区一致，安装前确认无同名包，测试后按 APK 摘要核对并卸载。未测量屏幕与扬声器的物理延迟。

[源码差异复核](evidence/2026-12-21-android-dash-recovery/source-review.json)保留原有 47 项通过声明。API 28 报告的模式为 `UNKNOWN`，解码器名称仅用于确认画面归属。REG-DEC 和 ERR-08 仍需可证明硬解的设备、严格策略与资源超限回退验证。CAP-PERIOD 和 CAP-DASH 还需其他设备及节目组合验证，本轮未新增整组通过。
