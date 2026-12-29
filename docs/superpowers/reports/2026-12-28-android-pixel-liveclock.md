# Android 直播直接取帧 · Pixel 6 Pro

2026-12-28 · Android 16 / API 36 · arm64 Release · 基线 `0065a20d` · Android 候选 `18cba1a7`

三种协议均观察到默认流畅、切入低延迟、暂停交付 4 秒后恢复、切回流畅、停止后重开的实际视频帧。498 个采样点中 497 个能解出帧号。**CAP-LIVE 保持开放**，本轮只有单次源到视频表面的基线，未冻结发布目标，未测量面板发光时间。

[预定方案](evidence/2026-12-28-android-pixel-liveclock/plan.json) · [原始时间及播放器状态](evidence/2026-12-28-android-pixel-liveclock/observations.json.gz) · [分段统计](evidence/2026-12-28-android-pixel-liveclock/results.json) · [构建摘要](evidence/2026-12-28-android-pixel-liveclock/builds.json)

## 观测

表中各模式列为取帧时画面年龄上界的中位数，单位为毫秒。切入低延迟后先观察 8 秒，再仅暂停媒体交付 4 秒，源和时钟继续运行。等待时间取播放器累计再缓冲时长之差，切换和停供分开计算，首次启动另计。

| 协议 | 初始流畅 | 低延迟（停供前） | 切换等待 | 停供新增等待 | 恢复后切回流畅 | 重开 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| HLS | 4023.1 | 4033.1 | 0 | 1409 | 5450.7 | 3641.6 |
| HTTP-FLV | 1187.8 | 1185.0 | 0 | 3013 | 4317.7 | 1254.2 |
| RTMP | 1238.9 | 1266.7 | 1853 | 2950 | 4323.4 | 1301.2 |

- HLS 第一次取样未通过互补条纹校验，保留为缺测。恢复交付后，首次采到源端恢复后生成的帧分别用时 5439.8、4554.1、4504.5 毫秒。这包含之前已经进入缓冲的画面及采样间隔，不能直接当成卡顿时长。
- RTMP 切到低延迟时重连一次，随后停供期间没有新增重连。首次与重开均报告 `c2.exynos.h264.decoder`，中间三次阶段起点的解码器标识为空，未据此推断解码方式。HLS、HTTP-FLV 重连计数未提供。
- 本轮没有观察到切换后画面年龄明显降低。HLS 每片 1 秒，未写入节目日期。无节目时钟的追赶条件见[播放窗口说明](2026-12-23-android-hls-window.md)。跨设备旧记录及[早期直播追赶](2026-12-21-android-live-catch-up.md)未重跑。

## 方法与限制

[自制源](evidence/2026-12-28-android-pixel-liveclock/source.py)每秒生成 10 张 320×180 明文图案，以 H.264 和静音 AAC 发送。源时钟在将每帧写入编码管道前记录。每帧为 16 位标记和逐位互补条纹，4 位前缀和 12 位序号。HLS 使用滚动列表，HTTP-FLV 按连接启动编码，RTMP 使用校验过的本机 MediaMTX。三种协议分别运行，使用同一生成规则，不保证不同连接有相同帧相位。帧间隔最大值分别为 150.7、202.3、120.8 毫秒，以逐帧实际单调时间计算。

[Flutter 入口](evidence/2026-12-28-android-pixel-liveclock/clock.dart.template)在每次 [PixelCopy](evidence/2026-12-28-android-pixel-liveclock/Clock.kt.template) 前后分别向 Mac 本机时钟服务读数，USB 回环的往返开销包含在区间中。两次读数分别减去帧的生成时间，得出取样时的年龄区间。保留重复帧，无法定位首次呈现的精确时刻。没有使用摄像头、没有读取受保护画面或保存屏幕图像。测试应用已卸载，临时 USB 回环映射已撤销。

[候选源码说明](2026-12-28-android-pixel-widevine.md)列出本轮 3 个 Android 产品文件变更。探针分析有导入顺序和分支括号两条提示。构建记录 SHA-256 为 `a7b9d76e57f23350337a64b37d738e21fc0165e03959bb672514196e574560aa`。运行以下命令可离线重新计算统计。

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-28-android-pixel-liveclock/verify.py
```
