# Android REG-VIEW 系统副屏重建验收

2026-12-30 · Pixel 6 Pro · Android 16 / API 36 · 候选 `38babaf8`

按确认的“按系统副屏验收，物理外接另列”范围，REG-VIEW 通过。此次只新增普通视频在应用独立副屏上的正向重建测试。沿用先前内屏 HDR 及受保护字幕、保护不足拒绝挂载和电视输出的记录。没有修改播放器、切换系统设置、抓取主屏或受保护像素。**物理外接重建未测**。本项不证明 HDMI 热插拔、HDCP 协商、外屏受保护播放或 Dolby Vision 信号。

## 真机结果

[自制样片](evidence/2026-12-30-android-pixel-screenview/media.sh)为 640×360、24 fps、无音轨的 AVC 视频。四个色块从第 20 秒开始左右对调。字幕从短字母换成长句。[Flutter 入口](evidence/2026-12-30-android-pixel-screenview/view.dart.template)使用正式 YlPlayerView、外挂 SRT 和居中的 48×32 洋红控件标记。应用音量为零，使用 `c2.exynos.h264.decoder` 和手机默认纹理路径。

[Android 宿主](evidence/2026-12-30-android-pixel-screenview/MainActivity.kt.template)在每次重建时分离 FlutterView 并释放原 Presentation、VirtualDisplay 和 ImageReader。复用同一 FlutterEngine 和播放会话，在仅容纳本应用内容的私有副屏创建新窗口。每次采样前检查实际视图的显示器编号，读取该副屏合成结果，记录计数、边界和四个色点。每阶段稳定 500 ms 后取两次样本，共 12 次。结果限于采样时点，未统计切换首帧的耗时或短暂闪烁。

| 副屏 | 操作 | 媒体位置 | 合成结果 |
| --- | --- | --- | --- |
| 6，960×540 | 开始播放 | 280–788 ms | 四象限依次为红、绿、蓝、黄，字幕 A |
| 6 | 暂停并移除视图 | 1,276 ms | 视频、字幕和控件标记像素均清零 |
| 7，768×768 | 重建并定位 | 两次均为 22,000 ms | 画面 768×432，纵坐标 168–599。四象限为绿、红、黄、蓝，字幕 SECOND VIEW |
| 7 | 恢复播放 | 22,310–22,805 ms | 几何与新字幕保持正确 |
| 8，896×600 | 播放中再次重建 | 24,068–24,564 ms | 画面 896×504，纵坐标 48–551。字幕纵坐标 499–518 |
| 8 | 关闭字幕 | 25,320–25,821 ms | 白字像素归零，画面和控件保留 |

[原始数值](evidence/2026-12-30-android-pixel-screenview/presentation.json)中，各可见样本四个色点与预期 RGB 完全相符，黑边没有越界亮点，居中控件标记均完整覆盖 1,536 像素。控件标记验证图层顺序，不代表触控测试。首版宿主在启动副屏 Activity 时被系统拒绝，第二版在 Presentation 刚创建时过早检查显示器。两次均未进入播放。最终版在取样时核对显示器，完成后已卸载临时包。

## 合并证据与边界

- [明文 PQ 视频](2026-12-29-android-pixel-pqsub.md)在原生视图重新挂载及同帧替换时分别保持第 230、330 帧。旧校验器按其原始提交 `ea8bd5a6` 的源码摘要复核。
- [受保护 HDR 字幕](2026-12-30-android-pixel-securepq.md)在内屏使用安全 HEVC 输出，系统记录为 BT.2020 PQ，现场观察确认白字清楚、没有残留，关闭字幕后背景仍变化。没有把普通副屏当作安全输出。
- [保护不足的副屏](2026-12-29-android-pixel-display.md)使用计数端口，挂载次数为零，随后内屏成功挂载。既有电视、AV1 及字幕边界记录保留在[验收声明](evidence/2026-12-30-android-pixel-screenview/acceptance/android-reg-view.json)中。
- [构建记录](evidence/2026-12-30-android-pixel-screenview/builds.json)核对候选中 Apple 插件目录外的 493 个文件和隔离插件的 164 个文件，另核对 APK 内样片摘要。隔离候选 Android 29/33，整体 62/102。实际工作区仍有 Apple 插件差异，不能据此发布。

## 复核

在仓库根目录运行下列命令，仅检查历史数据与候选台账，不访问设备。

```sh
e=docs/superpowers/reports/evidence/2026-12-30-android-pixel-screenview
python3 -B "$e/verify.py"
python3 -B "$e/inventory.py" --isolated
```

如需独立复现，使用 `prepare_probe.py` 指定新的构建目录，在其 `probe/host` 运行 `flutter pub get --offline` 和 `flutter build apk --no-pub --release --target-platform android-arm64 --target lib/pq.dart`。调试签名仅用于本地测试。经授权后可用 `run_probe.py` 依次传入 Pixel 的 ADB 序列号、APK 路径和新的记录路径。该脚本会临时安装并卸载应用。归档的离线检查绑定本次构建，不能用新结果覆盖原记录。
