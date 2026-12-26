# 小米电视公网 RTMPS 起播与 Android CAP-RTMP 验收

2026-12-26，MiTV-MTTP0，Android 9 / API 28，固件 2872，armeabi-v7a Flutter Release。Android CAP-RTMP 在验收快照 `a1078e89` 上通过。Android 尚未整组通过的项目由 14 减至 13。当前工作区另有未纳入该快照的 Apple 改动，整库发布仍受阻。

[原始采样（脱敏）](evidence/2026-12-26-android-mitv-public-rtmps/observations.jsonl.gz) · [构建、连接和运行结果](evidence/2026-12-26-android-mitv-public-rtmps/results.json) · [源码复核](evidence/2026-12-26-android-mitv-public-rtmps/source-review.json) · [整组声明](evidence/2026-12-26-android-mitv-public-rtmps/acceptance/android-cap-rtmp.json) · [复测入口](../../../tool/decoder_probe/android_budget/README.md#public-rtmps-on-mi-tv)

## 本轮新增的公网验证

IPTV-org、Free-TV 和范明明三份清单共 13,780 条记录，本次均无 RTMPS。没有更改频道协议或使用第三方推流地址。经授权，用 [srv.us 的非 HTTP 服务](https://docs.srv.us/non-http.html) 临时提供公网 TLS 入口。电视直接解析公网域名，使用播放器默认的证书链和主机名验证连接 443。TLS 在服务端终止，后段由临时 SSH 连接转到仅监听本机的 MediaMTX 1.21.1。仅允许读取随机路径的单条合成流，最多一名读者，发布需独立认证，管理接口关闭。

媒体为 FFmpeg 生成的 384×216、24 fps 移动彩条，H.264 Baseline 和静音 AAC。应用内音量为零。ADB 仅为地址交付与画面采样反向映射 19353，未代理媒体，未注入 DNS 或 CA。仅在测试应用占据焦点时采集中央扫描线特征。未验证物理扬声器、面板光学延迟或特定第三方频道。临时域名和私钥均未入库。

首次 ADB 流式安装超时，尚未开放入口。后续先传 APK 再比对 SHA-256 安装。以下三次使用同一 Dart 入口，保留失败记录。

| 构建 | 等待就绪、首帧及播放状态 ms | 拉流连接数 | 画面不同指纹数 / 有效采样 | 结果 |
|---|---:|---:|---:|---|
| 原版 | 6,604 | 2 | 1 / 3 | 黑画面，进度停在 0，触发停滞断言 |
| 诊断副本 | 6,562 | 2 | 1 / 3 | 重现二次拉流，触发停滞断言 |
| 修复版 | 5,768 | 1 | 38 / 38 | 持续播放 61,053 ms，进度推进 60,761 ms |

诊断记录显示 MStar AVC 解码器已就绪，缓冲 1,077 ms。公开 Surface 接入后，12:10:45.741 启用隧道模式，96 ms 后关闭原流，40 ms 后重新打开，缓冲归零。TLS 已经正常建立。此前仅看首帧回调会漏掉后续黑屏。

在本机型和 API 上，RTMP 和 RTMPS 交接时仅对已就绪、有缓冲、非广告的 MStar AVC 保持原渲染模式。保留可见 Surface、断线恢复和超时预算。RTMP 有独立的重试计数，起始值现在明确为 0。新增 JVM 回归在原版失败，修复后通过就绪、其他设备、其他解码器、空缓存、加载中、广告和 HTTP 七个分支。新增地址校验和单次交付测试两项通过，Dart 静态检查无问题。

修复版每次采样均处于播放态，重试、重连、再缓冲、丢帧、音频欠载均为 0。停止后进入 idle，两秒后仍为空闲。关闭公网入口前，服务端共接入一个发布端、一个读者，读者连接已关闭。三次运行均清除了测试包、映射、入口和临时密钥，未改系统音量或网络配置。

## 整组依据

| 范围 | 核验依据 |
|---|---|
| 经典 AVC、可选 AAC、握手及业务订阅 | [电视对端](evidence/2026-12-02-android-mitv-distribution-dns-rtmp/rtmp.json)、[OPPO 订阅抽验](2026-12-15-android-playback-stability.md) |
| 时间戳回退、回绕、限制其他编码 | [电视时间戳与格式](evidence/2026-12-02-android-mitv-rtmp-timestamps/results.json)、[增强视频和纯音频拒绝](evidence/2026-12-02-android-mitv-remaining-sweep/rtmp-profiles.json)。早期拒绝 RTMPS 的旧结果已由当前实测替代 |
| 停传、重连、取消、错误及预算 | [故障与重试](2026-12-21-android-rtmp-recovery.md)、[RTMPS 恢复](2026-12-17-android-rtmps-recovery.md) |
| 持续出画、输出切换、停止 | [OPPO 长播切换](2026-12-22-android-route-soak.md)、[电视 660 秒长播](2026-12-25-android-mitv-playback.md) |
| TLS 身份校验和外网播放 | [系统信任、错误主机名及未知签发者](2026-12-17-android-rtmps-system.md)及本次公网实测 |

以上历史场景仅复核证据，未重复播放。增强 RTMP、其他编码和纯音频继续按不支持处理。普通 RTMP 660 秒长播与公网 RTMPS 61 秒播放分别计量。

## 源码边界

以 `b6c55a2d` 的 646 个冻结文件为起点，核对原清单 `54e7f14c` 后，用实际测试包的四个 Android 产品源码变更生成独立验收快照。其余文件沿用冻结字节。对照 `f791f641` 和本轮 Android 修复复核历史证据。未将开发中的 Darwin 改动写入验收基线。发布检查继续要求全部平台匹配同一份完整清单。当前工作区与该清单的差异保留为 source_changed。
