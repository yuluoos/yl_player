# Android TVS 16 KiB 构建与订阅恢复

2026 年 12 月 20 日，播放器 `7f6725fb`，产品源码清单 `407314b5`。TVS 从 `a32d9588` 导出 1.2.10+3 的隔离副本，使用原锁文件及本地播放器覆盖。测试期间业务仓库新增的点播提交 `54a642a` 未编入本轮 APK。

## 结果和范围

[上轮检查](2026-12-20-apple-live-handoff.md)发现两个 64 位 APK 的宿主 `libnode.so` 仍按 4096 字节对齐。TVS 通过 CMake 导入已链接的库，只修改桥接库的链接选项无法改变这份输入。参考[上游修复](https://github.com/nodejs-mobile/nodejs-mobile/pull/154)，本轮验证了 [digidem 的 v18.20.4 构建](https://github.com/digidem/nodejs-mobile/releases/tag/v18.20.4)。这是第三方同版本候选包，不能与同名的上游压缩包互换。工具只读取本地文件，按发布资产 SHA-256 锁定内容，不下载、不改写已有目录。

| 产物 | 结果 |
| --- | --- |
| 三份预编译 Node 库 | 逐项检查 ABI 和全部 PT_LOAD，通过 16 KiB 对齐检查，均导出桥接所用的 node::Start |
| 三份分架构 Release APK | 各有 11 份库，两个 64 位 ABI 合计 22 份全部满足 16 KiB。三个 ABI 的 Node、FFmpeg 均与锁定散列一致 |
| AAB | 内嵌 R8 映射匹配。API 24、29、32 三组各 85 个分包。全部 255 包核对 ZIP 布局、DEX 和原生库，每组主包及三个直装包各核对 25 个播放器 JNI 入口与回调 |
| API 36 arm64 模拟器 | 系统页 16384 字节，直装包和 API 32 组的主包、arm64、xxhdpi、英文分包组合分别安装。两次冷启动均到达首页，设备 APK 散列匹配，均为 `pageSizeCompat=0` |
| 无网络权限的独立验证包 | 使用直装包内原样提取的 libc++、Node、Node 桥和播放器 FFmpeg。调用桥的 nativeIsRunning 后，测试 JNI 通过 node::Start 跑本地异步运算并写回私有文件，得到 `v18.20.4:arm64:42` 和退出码 0 |

[构建和设备记录](evidence/2026-12-20-android-tvs-16k/distribution.json)包含变更前后可核对的输入、构建版本、分架构制品和设备安装散列。TVS 保留其原有的压缩原生库配置。ZIP 检查与库内部 ELF 检查分别执行。armv7 只要求两个锁定库满足本次对齐检查，未授予其他 32 位依赖 16 KiB 资格。独立验证包未执行任何订阅脚本，也未覆盖完整的业务 Node 服务。

## 订阅和播放

在无外网、无音频输出的独立模拟器上，用 TVS 分包版及回环服务复测。首次添加收到 HTTP 200 HTML，页面显示未添加及建议，列表为空。第一次取样时还在加载，重复操作后取得完整提示。原地址改为有效 M3U 后成功保存两个频道。刷新再次返回网页，保留两条记录，界面说明未更新，参考编号与添加错误不同。冷启动可见两个频道。恢复正常响应后增加到三个频道，再次冷启动三条都在。

依次播放这三个频道。它们指向同一本地 H.264/AAC 样片生成的 HLS，三次界面均显示对应频道正在播放。服务送出 39 个非空分段响应。每次在视频区域取间隔约一秒的两张画面，三个通道的平均绝对像素差均大于零。该检查不能证明不同片源的身份、物理屏幕呈现或音画同步。详见[回环响应、界面和采样记录](evidence/2026-12-20-android-tvs-16k/subscription.json)。

TVS 的订阅错误、刷新事务和解析器 58 项通过。消费工程工具 31 项分别在 Python 3.9 和 3.12 通过。用例覆盖错误归档、最后一个 ABI 损坏、禁止覆盖已有输入、旧库混入、资源分包夹带 DEX 和遗漏分包。

## 复现

在新导出的 TVS 副本内使用本地播放器覆盖，准备其 Gradle wrapper 和 SDK。下列命令从播放器仓库根目录执行。`TVS` 指向隔离副本，`NODE_ZIP` 是上述发布资产 `nodejs-mobile-v18.20.4-android.zip`。对比上游旧输入时不要覆盖现有项目。

```sh
tool=tool/consumer_fixtures/android/tvs_node.py
python3 -B "$tool" stage "$NODE_ZIP" "$TVS/android/libnode"
python3 -B tool/test_consumers.py
```

使用 Flutter 3.50.0、JDK 21 和 NDK 28.2.13676358。执行 `flutter pub get --offline --enforce-lockfile`、`flutter build apk --config-only --release --split-per-abi` 并核对锁文件。仅在临时工程引入[分包任务](../../../tool/consumer_fixtures/android/app/build.gradle.kts)所用 import 和末尾的 buildReleaseSplits 注册块。离线 Gradle 禁用上传任务，使用原宿主本地调试签名。先用 `-Psplit-per-abi=true :app:assembleRelease`，保留 APK 的 R8 映射，再移除该参数运行 `:app:buildReleaseSplits`。两次均指定 android-arm、android-arm64、android-x64 和 lib/main.dart。最终执行以下核验。

```sh
out="$TVS/build/app/outputs"
python3 -B "$tool" audit "$out/flutter-apk" "$out/bundle/release/app-release.aab" \
  --splits "$out/bundle/release"
```

工具核对归档、库、APK 布局和分包载荷。另用现有 verify_release.py 的 verify_mapping、inspect_apk、verify_jni 核对两次映射和实际 DEX。使用 bundletool 1.18.3 生成分包，选定的四个分包用一次性本地密钥签名。模拟器镜像按 SDK 清单校验，测试后卸载临时应用、撤销回环转发并关闭临时设备。

## 发布边界

正式宿主尚未采用候选库，原 TVS 工作区及其忽略的库未改动。宿主需确认候选库来源，或从受信任源码自行构建并重新核定散列，再核验最终签名产物。未在 x86_64 或 armv7 上运行，也未替代[原发布检查](2026-12-17-local-release.md)中的其他消费端和远程 CI 条件。
