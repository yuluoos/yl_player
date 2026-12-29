# Android 受保护播放的后台恢复、跨段与续期故障

2026-12-29 · Pixel 6 Pro · Android 16 · arm64 Release · 从 `c5779013` 继续

沿用[前一轮的官方 CENC 视频轨和 Google 20 秒续期策略](2026-12-29-android-pixel-provision.md)。旧包与上一轮修复包逐字节一致。重新安装后系统可以打开安全会话，未再次预配。许可通过 USB 转发到官方主机，手机端校验 TLS。未获取音轨、受保护像素或许可内容。新测试只针对尚未覆盖的故障与生命周期组合。

## 后台恢复

播放期间回到桌面约 3 秒。一次窗口状态查询没有匹配到 STOPPED，随后从同一进程的系统事件确认 pause、stop、restart、start、resume 依次到达，stop 至 restart 相隔 2783 ms。暂停时进度保持在 2195 ms。返回后原会话继续使用受保护视图和安全硬解，停止前进度 41377 ms。未独立量测恢复后的物理画面。

停止时有一笔正在连接的续期请求。原生记录出现一次 `session.stale`，没有对应的播放失败事件，停止后会话和视图已清空。原探针在清理时仍有一项连接计时未结束。这个现象与下面的断网用例分开记录。

## 播放中续期断网

[测试服务](evidence/2026-12-29-android-pixel-renewal-faults/probe.py)允许第一次 TLS 连接正常完成，从第二次起不响应握手，未把第二次连接转发给服务商。沿用的播放探针按连续 40 秒判定，所以故障场景中的 `passed=false` 保留原值。独立检查要求初次出帧、单次续期被阻断、只发出一条会话级超时事件，且原生日志、事件和失败状态三者的诊断编号相同。

原实现关闭原始 TCP 套接字后，Dart 的 TLS 握手 Future 仍可能一直等待，HttpClient 无法结束连接任务。新实现让关闭信号同时结束连接任务，继续关闭迟到的安全套接字，不改变证书检查、截止时间或重试策略。两条新增的回环测试先在旧实现上失败，修复后均通过。断言同时核对对端关闭、连接阶段结束和外层传输结束。没有据此推算常驻内存变化。

## 受保护双段播放

[派生清单](evidence/2026-12-29-android-pixel-renewal-faults/period.py)取第一个 12 秒分片作为第一段，第二段通过独立路径引用相同的原始加密视频。两段使用相同保护描述和密钥标识。它验证跨段加载，不覆盖密钥轮换。

首次播放越过 12 秒边界并请求了第二段的初始化与媒体范围。第五次许可传输返回后，系统报告 `ERROR_DRM_LICENSE_PARSE`，播放停在 20340 ms，公开错误仅为 `drm.session_failed`。没有记录响应正文，也没有足够证据认定服务商返回了错误数据。

API 31 起根据 [MediaDrm 结构化错误码](https://developer.android.com/reference/android/media/MediaDrm.ErrorCodes)区分解析失败、请求被拒、明确过期和保护不足。旧系统和未知错误保留通用失败。两条新增 JVM 用例覆盖上述映射、旧系统及不读取厂商诊断文本。映射只改进故障归因，不会跳过系统校验或重放许可。

修复版第一次加载在 Mac 未建立上游连接时遇到命令级许可超时，未进入续期。重新连通后，续期断网返回一次会话级 `drm.license_timeout`，连接和传输两项计时均以失败结束，没有残留计时。另在九次成功传输后阻断最后一次握手，播放器在进度 45629 ms 后主动停止。两项计时都已收尾，未出现播放失败事件，释放时仍有一次独立的 `session.stale` 日志。

| 跨段实验 | 观察结果 |
| --- | --- |
| 原包，12 秒分界 | 第五次许可交换后系统报告许可解析失败，进度 20340 ms |
| 仅改进错误归因与握手清理，12 秒分界 | 两次停在 20208 和 20706 ms，均为 `drm.license_response_invalid`，状态、事件及原生日志编号一致 |
| 同一中间包，24 秒分界 | 通过 24 秒边界，停止前播放到 45347 ms |
| 按段隔离，原 12 秒分界 | 10 次许可传输成功，播放至 44542 ms。12076 ms 处一次采样为缓冲，下一次已恢复播放 |

[Media3 会话管理器](../../../packages/yl_player_android/android/src/main/kotlin/dev/ylplayer/yl_player_android/YlMedia3DrmSessionManager.kt)此前只比较 prepare 周期与初始化数据，导致两个独立的 Period 共用密钥会话。现在还核对 MediaPeriodId。跨段各自申请许可，同段同初始化数据继续共享，保留四会话上限。无 Period 标识的调用只能与同样没有标识的调用共享。对照包的 Dart 二进制相同，修改范围见[按段隔离差异](evidence/2026-12-29-android-pixel-renewal-faults/period.diff)。这条样片验证了隔离可以消除原来的终止故障，未证明系统内部解析失败的具体成因，也未证明无缝切换。

## 提供方拒绝与诊断

按照 [Shaka 官方教程](https://github.com/shaka-project/shaka-player/blob/main/docs/tutorials/license-server-auth.md)，仅保留 Sintel 清单的最低码率 AVC 视频轨，向指定的 header_auth 端点发送一次未附认证头的 Widevine 请求。手机校验官方证书。提供方返回 HTTP 401，播放器在加载后 1453 ms 报告命令级 `drm.license_denied`，不可自动重试。命令和原生日志编号相同，未发布播放会话或视图。原探针以播放成功为目标，拒绝场景的原值仍为 false。离线校验另查 401、唯一请求、错误标识及空闲状态。没有进行认证成功测试。

脱敏核查只覆盖测试进程的 flutter、YlPlayer、ExoPlayerImplInternal 标记及播放器公开错误。匹配到的 URL 均为 Flutter 官方文档。两条早期记录在系统日志轮转前已完成 URL 分类，保留 priorUrlCheck 标识。仅计数 MediaDrm 的许可解析错误，未保存厂商原始日志。未核验其他应用或所有系统日志。

## 复核

[构建记录](evidence/2026-12-29-android-pixel-renewal-faults/builds.json) · [逐次观察](evidence/2026-12-29-android-pixel-renewal-faults/observations.json) · [单测记录](evidence/2026-12-29-android-pixel-renewal-faults/tests.json)

从上轮插件候选 `6960d649` 叠加两个 Kotlin 文件和一个共享 Dart 传输文件得到候选 `9af6fef2`。核对了 161 个 Android 插件文件。测试宿主的许可连接转发和只记录 HTTP 状态的改动见[测试副本差异](evidence/2026-12-29-android-pixel-renewal-faults/transport.diff)。未修改设备网络配置，临时应用已卸载，转发已清空。构建记录 SHA-256 为 `be597447bb5d30203cec91ad4bf9b5972eb8629ebd0bc8ac5237963e3643004d`。

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-29-android-pixel-renewal-faults/verify.py
```

ERR-07 的拒绝、超时与[上轮到期](2026-12-29-android-pixel-provision.md)现有分项证据。断网由本地测试服务控制。正式源码复核、轮换期间的失败处理和完整诊断脱敏仍有缺口。CAP-DRM 还须补真实密钥轮换、切轨、外接保护及字幕。冻结台账维持原整组结论。

## 停止时的 session.stale 复核

从 `43bd91f6` 继续。前述后台恢复、主动停止以及[跨段复测](2026-12-29-android-pixel-period-lookahead.md)中曾看到停止附近的一条 `session.stale`。本轮只隔离停止路径。在同一台 Pixel 6 Pro 上分别安装两个 arm64 Release 临时包。使用相同的官方 Widevine 纯视频样片、Google 测试许可、USB 加密转发和安全硬解。首帧后进度超过 1 秒即停止，等待下一帧 Flutter 清理，再延迟 1250 ms 读取状态。每包只产生一次许可传输。没有再次预配或复跑跨段、续期故障及后台场景。

| 观察项 | [原实现](evidence/2026-12-29-android-pixel-stop/before.json) | [修复版](evidence/2026-12-29-android-pixel-stop/fixed.json) |
| --- | --- | --- |
| 停止前进度 | 1119 ms | 1066 ms |
| Flutter 在输出清空后销毁组件 | 1 次 | 1 次 |
| 原生收到迟到解绑 | 1 次 | 0 次 |
| 原生移除登记 | 1 次 | 1 次 |
| session.stale | 1 次 | 0 次 |
| 停止命令耗时 | 71 ms | 105 ms |
| 返回后再次确认空闲 | 1258 ms 后 | 1257 ms 后 |

原实现清空 Dart 输出后仍将旧组件的解绑发给原生。当时注册记录还在，解绑未通过当前视图校验，随后才移除记录。两包公开状态均无播放错误，所以仅检查 stop 成功无法发现这条诊断。以上为单次对照，不能据此判断停止性能变化或推断历史上所有同名诊断的来源。

`AndroidDrmChannel.detach` 现在只为仍归当前组件持有的输出身份和 viewId 发送解绑，并在等待回包之前同步清除挂载及首帧确认。原生身份校验、错误映射和日志未改。两包的 classes.dex 摘要相同，测试副本仅增加[原生登记标记](evidence/2026-12-29-android-pixel-stop/registry.diff)和[组件销毁标记](evidence/2026-12-29-android-pixel-stop/unmount.diff)。测试结束后均确认卸载及转发清空。未采集画面、请求体或许可。

新增 5 条 Dart 单测在旧版均失败，修复后均通过。覆盖停止后销毁及旧身份挂载拒绝、切源复用 viewId、同一输出重新挂载、重复解绑和挂载回包迟到。格式检查、定向静态分析通过。只覆盖停止时的诊断，REG-DIAG 仍需完整日志脱敏和轮换错误关联。

[构建与测试记录](evidence/2026-12-29-android-pixel-stop/builds.json) · [测试入口差异](evidence/2026-12-29-android-pixel-stop/stop.diff) · [观察脚本](evidence/2026-12-29-android-pixel-stop/observe.py)

候选 `b4a4ddcd` 相对 `3ba46e2f` 仅变更 Android 插件的 `android_drm.dart`。构建记录 SHA-256 为 `8e1df6ac9a1fea518382fda0a83de818832d9db4c34b36eabee0d963479eb41d`。

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-29-android-pixel-stop/verify.py
```

## 跨密钥超时与日志脱敏复核

[Pixel 日志与错误关联报告](2026-12-29-android-pixel-rotation.md)确认切换到不同密钥标识后，许可超时的原生诊断、事件及状态编号一致。两端已修复桥接对象的字符串泄漏风险。官方双保护描述轮换样片仍返回 `drm.unsupported`。后续报告 SHA-256 为 `6f114b5dc951d552db97c55d5327fd612aa5518e06de794013d8b51fabd34775`。

## 双保护描述与轮换播放复核

[Pixel 双保护描述及慢许可复测](2026-12-29-android-pixel-entitlement.md)已覆盖 5 个密钥变化点。最后一次许可慢于单片时长的卡顿在片尾定向复测中已消除。后续报告 SHA-256 为 `5a28978ecce2cdadf49eee696698faa71b63e833e53a310b0565fff06715015d`。

## 受保护切轨与字幕复核

[Pixel 受保护切轨与字幕](2026-12-29-android-pixel-tracks.md)确认两个不同密钥标识的视频轨双向切换、恢复自动选档、内屏 SDR 外置字幕时钟及触控。外接保护和 HDR 字幕仍待验收。报告 SHA-256 为 `b1a42c0ea6a8782c41ba8cbd3d7c8a07b5797d98fbd24381eb59b56caa93dd9b`。
