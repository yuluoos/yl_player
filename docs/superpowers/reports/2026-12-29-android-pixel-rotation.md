# Android Widevine 日志脱敏与跨密钥错误关联

2026-12-29 · Pixel 6 Pro · Android 16 · arm64 Release · 基于 `9593499e`

本轮确认了不同密钥标识的两个 DASH Period 交接时，第二次许可超时只产生一条会话失败事件，原生诊断、事件和状态共用同一编号。另一个带两份 Widevine 保护描述的官方轮换样片在申请许可前被拒绝。成功安装轮换后的密钥并持续出帧仍待验证。

## 桥接对象

Android Pigeon 默认生成的字符串表示会包含媒体地址、请求头、凭据、交换标识以及许可请求和响应字节。这里发现的是对象被打印时可能泄漏数据的风险，未发现历史日志已泄漏真实许可的证据。

在[生成流程](../../../packages/yl_player_android/tool/generate_pigeon.sh)加入[脱敏步骤](../../../packages/yl_player_android/tool/redact_pigeon.py)。两端各有五个返回值改为类型名与固定占位符。逐行对比确认消息字段、序列化及标签未变。新增 Dart 和 Kotlin 测试使用合成字节，旧实现各失败一次，修复后均通过。Dart 测试同时验证通道编解码往返，Kotlin 测试核对原始字段值。定向静态分析通过。

## 跨段换密钥时阻断许可

[受控清单](evidence/2026-12-29-android-pixel-rotation/fixtures.py)取此前使用的 [Media3 公开 CENC 视频](https://github.com/androidx/media/blob/release/demos/main/src/main/assets/media.exolist.json) 前 12 秒，并在第二段引用 [Shaka 公开教程](https://github.com/shaka-project/shaka-player/blob/main/docs/tutorials/license-server-auth.md) 的 Sintel AVC 视频。对每段核对清单 default_KID 与原始 MP4 初始化段 tenc 中的标识，确认两段标识不同。未更改加密视频字节，只保留比较结果。只使用视频轨，不读取受保护画面。

第一段通过原授权 USB 加密转发到 Google 测试许可服务，TLS 由 Pixel 验证。第二段的握手只在本机等待，不转发给提供方。未请求 Shaka 教程的授权服务。未再次预配。

| [真机观察](evidence/2026-12-29-android-pixel-rotation/rotation.json) | 结果 |
| --- | --- |
| 首段 | 安全硬解、受保护视图，进度 1077 ms 时确认播放 |
| 第二段 | 收到 7 个视频范围请求，第二次许可传输在约 10 秒后超时 |
| 失败状态 | 进度 12046 ms，原会话 failed，未自动重试 |
| 故障关联 | 原生日志、唯一失败事件和失败状态均为 `drm.license_timeout`，编号 `d84c8615-5c61-4f3f-a8f1-4b204cccce1d` |
| 停止 | 空闲，无会话、无受保护视图，传输计时已收尾 |

此处验证了换密钥失败的关联。样片由两个不同视频组成，第二段许可没有实际返回，不能说明同一节目连续轮换成功。

## 官方轮换样片

[Shaka 官方目录](https://github.com/shaka-project/shaka-player/blob/main/demo/common/assets.js) 中的 Widevine Entitlement Key Rotation 使用 [llama.mpd](https://storage.googleapis.com/eme-test/widevine-test-content/entitlement/llama.mpd)。取前 7 个纯视频分片作为输入，每片有两份不同的 Widevine PSSH，后 5 片还有 seig 样本组。只调整测试清单的资源位置、时长与轨道范围。

[Pixel 实测](evidence/2026-12-29-android-pixel-rotation/dual.json)在发出许可请求前返回命令级 `drm.unsupported`，原生诊断编号与公开错误一致。没有发布会话或视图。结果与现有多份初始化数据拒绝规则一致。本轮没有选择、合并或改写保护描述。该样片的 Entitlement 兼容性仍未通过。

## 日志审查

在本机媒体地址、查询参数、普通请求头、Authorization 和 Cookie 放入合成标记，服务端确认收到。独立的回环许可用例还标记了许可 URL、认证头、403 状态文字、响应头及响应体。仅检查测试进程在 logcat 可读缓冲区内的输出，不保存原始日志、许可、请求体或真实凭据。[观察脚本](evidence/2026-12-29-android-pixel-rotation/observe.py)核对每个进程的起止标记和诊断条数。

| 场景 | 日志行数 | 敏感特征命中 | Media3 栈特征行数 |
| --- | ---: | ---: | ---: |
| 跨密钥超时 | 6558 | 0 | 9 |
| 双保护描述拒绝 | 399 | 0 | 7 |
| [本地 403 初查](evidence/2026-12-29-android-pixel-rotation/canary.json) | 272 | 0 | 9 |
| [本地 403 提示复核](evidence/2026-12-29-android-pixel-rotation/checked.json) | 268 | 0 | 9 |

初查的公开文本检查为 false，原始结果保留。检查器把固定提示中的普通单词 authorization 当成了认证头。只为这一项调整[测试匹配规则](evidence/2026-12-29-android-pixel-rotation/canary.diff)，另要求逐字匹配固定提示。复核通过，两包 classes.dex 相同，仍完整检查全部合成标记。两次本地 403 均返回命令级 `drm.license_denied`，各自与原生编号一致，无播放会话。

四轮共 7497 行，没有命中已设置的标记、凭据格式、受测源地址、长字节串或未脱敏桥接对象特征。YlPlayer 和 Flutter 标签未命中栈特征。ExoPlayerImplInternal 仍输出异常调用栈，共命中 34 行。未修改宿主全局日志设置。统计只涵盖这几次测试进程的可读输出，无法证明任意系统、厂商或其他进程的日志均无敏感信息。

## 离线复核

[构建记录](evidence/2026-12-29-android-pixel-rotation/builds.json) · [临时宿主差异](evidence/2026-12-29-android-pixel-rotation/entry.diff) · [离线断言](evidence/2026-12-29-android-pixel-rotation/verify.py)

核对 161 个 Android 插件文件。候选 `e8ba6db6` 相对 `b4a4ddcd` 只改两个产品生成文件。两次临时安装均已卸载并清空本轮转发。构建记录 SHA-256 为 `c0c6a8289f2da76834f3a4488f0faaeb97ff24bdd4ca279a2791666ccfdac559`。

```sh
python3 -B docs/superpowers/reports/evidence/2026-12-29-android-pixel-rotation/verify.py
```

REG-DIAG 仍待统一发布源码上的跨错误类型复核及第三方异常栈审查。ERR-07 保留拒绝、到期、超时的既有证据，尚待统一发布源码确认。CAP-DRM 的轮换成功、切轨、字幕和外接保护仍需独立验收。
