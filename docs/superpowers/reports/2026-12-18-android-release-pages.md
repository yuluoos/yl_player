# Android Release 的 16 KiB 页兼容性检查

以 `d219e4cc` 为基线，补充[独立应用与 JNI 检查](2026-12-18-android-release-jni.md)。历史范围见[本地验收记录](2026-10-28-remaining-local-acceptance.md)。本次只改消费端的发布检查和回归测试，播放器及预编译 JNI 库保持原样。

## 复现 ZIP 对齐检查的盲区

用 NDK 28.2.13676358 的 `aarch64-linux-android24-clang` 编译一个只返回整数的共享库，链接参数为 `-shared -fPIC -Wl,-z,max-page-size=4096`。用 `llvm-readelf -lW` 确认三个 PT_LOAD 的 p_align 均为 0x1000。将该库添加到 Flutter 3.50.0 独立应用的 `lib/arm64-v8a/libpages.so`，重新执行 `zipalign -P 16 4`。

同一个反例 APK 通过了 `zipalign -c -P 16 4` 和基线校验器。新校验器拒绝了它，指出 `libpages.so` 的第 1 号程序头对齐值为 4096。反例 SHA-256 为 `5dc01d87029443aae87583de3ee4220ed82366b87b60228c533881f968f796c8`，未安装。

## 检查范围

APK 中每个 `lib/<abi>/*.so` 均按目录核对 ELF 位数和机器类型，检查程序头表边界及全部 PT_LOAD 的文件范围和内存大小。对齐值必须是至少 16384 的二次幂，虚拟地址与文件偏移对该值取余必须相等。允许非零偏移和 64 KiB 对齐。非加载段不受此限制。保留原来的 ZIP 对齐、JNI 摘要、R8 映射及 DEX 方法检查。

## 两套工具链

在 macOS 上用 JDK 17、Android Build Tools 36.0.0 和各自的 Flutter 模板运行 `sh tool/check_consumers.sh --android-only`。两套独立工程均完成 Debug 与 Release 构建。3.44.0 使用新脚本完成整套检查，3.50.0 在构建后对原 APK 和映射文件重跑新校验器。没有调整仓库 Gradle 版本。最初镜像源预取额外 Android 内部构建组件时返回 HTTP 522，实际独立应用和测试包使用默认依赖源完成构建。

| Flutter | Gradle / AGP / R8 | 未签名独立 APK 的 SHA-256 |
| --- | --- | --- |
| 3.44.0 | 9.1.0 / 9.0.1 / 9.0.32 | `23ac3980c62a07718853340b4a4f39b19cfa804d1a003cc3e047b07eee1b7e5f` |
| 3.50.0 | 9.5.0 / 9.3.1 / 9.3.16 | `373f9c814d9643a999951e62fb70450f5e90fd1233a6300acdb72dcba19b0cf8` |

另用相同代码和本地素材分别构建两个调试密钥签名的 Release 播放测试包。四个 APK 各有 9 个共享库，覆盖 arm64-v8a、armeabi-v7a 和 x86_64。每包 30 个加载段，逐库以 NDK `llvm-readelf -lW` 复核，最小对齐值为 16384 或 65536。四包均通过独立校验器。

- Flutter 3.44.0 播放包 SHA-256 为 `2ec2b917db0a6426a5927760cb46133ab6bda2490dea10cf5bb594898eb13fbb`。
- Flutter 3.50.0 播放包 SHA-256 为 `8519329200b47e32f58e917459b1faa611331dd85eaf5b79dcd4a7ca42850ce6`。

## Android 16 模拟器，API 36，arm64-v8a

使用 Google APIs 16 KiB 系统镜像 r07，系统构建 `BE2A.250530.026.F3/13894323`。启动后 `getconf PAGE_SIZE` 返回 16384。每次全新安装并冷启动，包管理器报告 `pageSizeCompat=0`，设备 APK 摘要与对应构建一致。每次核验后卸载。

沿用[OPPO 的四轮静音播放顺序](2026-12-18-android-release-jni.md)。表内三列播放位置均为暂停、定位到 2000 ms 并恢复后的采样值，单位为 ms。MKV AVC 走 Media3，AVI AVC 走 managedFallback，均报告 `c2.goldfish.h264.decoder`。每次均检查首帧、音轨和进度。四轮停止都回到 idle，进度归零、呈帧标记和音轨清空。

| Flutter | 冷启动 | MKV AVC | AVI AVC | MKV AV1 | 再载 MKV AVC |
| --- | ---: | ---: | ---: | --- | ---: |
| 3.44.0 | 1 | 2802 | 2679 | 拒绝 | 2702 |
| 3.44.0 | 2 | 2633 | 2703 | 拒绝 | 2602 |
| 3.44.0 | 3 | 2846 | 2632 | 拒绝 | 2787 |
| 3.50.0 | 1 | 2799 | 2667 | 拒绝 | 2789 |
| 3.50.0 | 2 | 2610 | 2699 | 拒绝 | 2605 |
| 3.50.0 | 3 | 2845 | 2678 | 拒绝 | 2852 |

18 次 AVC 播放通过。6 次 AV1 均返回 `decoder.unavailable`，每次测试应用都报告一次失败。模拟器列出了 dav1d 组件，但 `YlPlatformAv1.available` 限定 API 31、已测 OPPO 固件和指定媒体模块版本。此模拟器在系统版本和固件检查时即被排除。未放宽[软解准入条件](2026-12-15-android-decoder-profiles.md)，未将拒绝计作播放通过。

停止阶段出现向已退出线程发送消息的 `LegacyMessageQueue` 警告。首轮日志涉及 Media3 的 `ListenerSet`、`DefaultAnalyticsCollector` 和系统 `MediaCodec.postEventFromNative`。六轮均能在 AV1 被拒后再次播放 AVC，未观察到崩溃。警告的根因及长期影响仍需单独排查。

本次未在 16 KiB 物理设备上复测，未人工验收画质和声音，未验证商店签名、分发拆包或完整远端 CI。保留发布清单原状态。
