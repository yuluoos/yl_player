# Android REG-DIAG 日志脱敏与错误关联验收

2026-12-29 · Pixel 6 Pro · Android 16 · arm64 Release

候选源码 `210f3b8f` 的 REG-DIAG 整组通过。Android 通过 26/33，剩余 7 组。基线为 `a523b40a`。工作区同时存在的 Apple HLS、原生测试、消费端测试和报告没有纳入候选。

## 故障和修复

上轮 [410](evidence/2026-12-29-android-err07-unified/http410.json) 与 [503](evidence/2026-12-29-android-err07-unified/http503.json) 各有 9 行栈特征，全部出自 ExoPlayerImplInternal。检查本机依赖 Media3 1.11.0 的字节码发现，播放错误在播放器监听器收到回调前已经传给 Media3 Log。关闭栈打印仍会留下异常消息，解析器也可能把外部输入拼入普通日志。

首次创建 [Media3 引擎](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlMedia3Engine.kt)时安装[固定输出的日志实现](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlMedia3Diagnostics.kt)。调试和信息日志省略，警告和错误保留级别和固定组件标记。原始标签、消息、异常对象不外传。业务错误仍由 YlPlayer 提供稳定错误码和诊断编号。

**接入影响**　Media3 的日志接口是进程级的。这会替换此前安装的 Media3 日志器，同进程其他播放器也受影响。多播放器共享一次安装，释放后继续保护迟到的日志。宿主后续若替换该日志器，须自行处理脱敏。系统和厂商组件直接写出的日志不在这个接口控制范围内。

另一个问题出在 HLS 清单解析。Media3 明确报告清单格式错误后，原来的统一容器分类触发了原生回退，重复加载同一份清单，最后误报解码器不支持。[修复](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlMedia3Core.kt)仅对 HLS 的 `ERROR_CODE_PARSING_MANIFEST_MALFORMED` 返回 `source.invalid`，保留明确错误、取消、DNS 和拒绝的优先级。其他清单、媒体容器及解码错误保持原分类。

## 本轮设备记录

使用独立应用、静音、本地回环服务、合成无声 H.264 分片和本地已有的加密纯视频轨。许可服务只读完本机请求并返回预设失败，没有外部许可请求、设备预配、受保护像素采集或原始日志落盘。程序按 PID 检查所有日志缓冲区，只保存观察值、诊断编号和计数。临时包与 USB 转发均已清理。

| 记录 | 请求与结果 | 进程日志行数 |
| --- | --- | ---: |
| [许可 502](evidence/2026-12-29-android-regdiag/local.json) | 一次 POST，命令级 drm.license_failed，不可重试，未创建会话 | 242 |
| [HLS 分片 504](evidence/2026-12-29-android-regdiag/budget.json) | 已出首帧。失败分片仅两次请求，一次重试，计划 350 ms，服务端两次响应时间相差 477 ms | 250 |
| [错误清单修复前](evidence/2026-12-29-android-regdiag/before-invalid.json) | 两次清单请求，decoder.unsupported。旧观察器的 passed 只代表命令被拒绝及已清理，此项分类判为失败 | 63 |
| [相同清单修复后](evidence/2026-12-29-android-regdiag/invalid.json) | 一次清单请求，零分片，命令级 source.invalid，不可重试 | 63 |

504 的重试事件和终止事件分别对应独立诊断编号，另有两条 HTTP 响应记录。终止事件与失败状态的会话、编号、错误码、作用域和可重试标志一致。可重试标志为真，未突破显式的一次重试预算。初次准备 HLS 用例时所用分片未能建立播放会话，这次尝试不计入验收。改用可独立解码的 8 秒自制分片后核对了真实首帧和播放进度。

四份有效观察共 618 行，每份均检测到 Media3 固定的播放错误标记，7 个原生诊断编号互异。凭据、回环地址、媒体标记、长数据、未脱敏桥接对象、异常类型和栈特征均未命中。计数只覆盖上述输入和进程，不能推断所有厂商日志均安全。

[构建与 5 项新增单测](evidence/2026-12-29-android-regdiag/builds.json)记录两包摘要。首包验证日志修复和重试预算，同时暴露清单分类错误。第二包只修改 HLS 清单错误分类，Dart 二进制相同，仅重测错误清单。新日志测试覆盖不可信对象、带凭据的消息和标签、日志级别、写入失败。分类测试覆盖回退决策和其他失败优先级。

## 跨错误类型复核

[离线核对程序](evidence/2026-12-29-android-regdiag/diagnostics.py)比对现有 46 个原生错误码与[已验证的映射表和回归记录](evidence/2026-12-20-retry-diagnostics/checks.json)。下表沿用此前通过的设备与消费端证据，没有重跑已通过场景。

| 范围 | 复核内容 |
| --- | --- |
| ERR-01、11 | TVS 订阅返回网页与多线路汇总，消息及日志中未出现测试路径和查询标记 |
| ERR-02、03 | 代理 DNS 诊断和屏幕引用一致，HTTP 403 区分媒体与脚本宿主请求，保留不可重试的媒体拒绝和原会话 |
| ERR-04、05 | 脚本执行超时、缺少宿主接口、返回值无效分别记录 |
| ERR-06 | RTMP 握手、已建立连接中断及既有重试预算，保留[后续重试分类修复](2026-12-20-retry-diagnostics.md) |
| ERR-07 | [八份许可错误](2026-12-29-android-err07-unified.md)及本次 502，拒绝、过期、续期及跨密钥超时沿用原证据 |
| ERR-08、09 | 强制硬解拒绝、两轮真实软解超预算、Dolby 不支持与容器错误分别核对 |
| ERR-10 | 两次字幕窗口错误的编号、不可重试标志、路径脱敏及原有字幕错误作用域 |
| ERR-12 | 取消、替换、未知错误及两次冷启动关联，旧会话不覆盖新错误 |

## 源码和发布检查

候选只变更 Android 日志实现、安装入口、HLS 错误分类和接入说明。复核测试副本的 162 个插件文件与 59 个播放器 Dart 文件。[逐组复核记录](evidence/2026-12-29-android-regdiag/source-review.json)保留原 58 份声明的判据与附件。索引上限为 1000，原有 AV1 CPU 报告仍由旧声明附件按路径和摘要校验，移除未被任何行直接使用的索引别名。REG-DIAG 原有 20 个引用中的 P01 计划改由新声明直接校验。

以下命令离线还原候选并调用原发布检查器。全库候选 59/102，另 17 项未完成整组验收、26 项缺外部条件。工作区源码与候选不同仍会触发 source_changed。

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-29-android-regdiag/verify.py --isolated
python3 -B tool/release_readiness/check.py
```
