# Android 系统信任链下的 RTMPS 直播实测

2026 年 12 月 17 日，OPPO CPH2065（Android 12 / API 31）通过系统默认证书校验后，连续播放受控 H.264/AAC 直播 60 秒。主机名不匹配和未知签发者均触发不可重试的 `RTMP_TLS_FAILED`。

## 资源与测试范围

本次读取的订阅有 30 条 RTMP、0 条 RTMPS。[IPTV-org 总表](https://iptv-org.github.io/iptv/index.m3u)当次也没有 RTMPS 地址。公开搜索未找到能确认获准直接拉流的外网 RTMPS 频道。未尝试向第三方推流或改写频道协议。

使用仓库中的 H.264/AAC 素材，由 FFmpeg 循环送至本机 MediaMTX。TLS 服务只监听回环地址，经 ADB 反向映射连接手机。独立 Android 测试包将域名解析到回环地址，生产代码默认仍使用系统 DNS。实际连接由插件的 RTMP 数据源和传输层建立，Media3 使用 FLV 提取器、静音播放器和前台 SurfaceView。

服务端使用 [local-ip.co 提供的开发证书](https://local-ip.co/)及 [GlobalSign 的 R46 到 R3 交叉证书](https://support.globalsign.com/ca-certificates/globalsign-cross-certificates)。主机端以手机系统自带的 R3 根证书单独验证了证书链和域名。手机端没有导入 CA 或放宽主机名校验。开发证书的配套密钥公开共享，仅限隔离回环测试，无法证明服务器身份独占。临时密钥未写入 APK 和仓库，测试后已删除。

## 结果

| 情形 | 匹配预期的 SNI 次数 | 完成握手次数 | Android 结果 |
| --- | ---: | ---: | --- |
| 正确域名和受信证书 | 1 | 1 | TLS 1.2，音视频正常推进 |
| 同一证书，错误域名 | 1 | 0 | TLS 失败，不重试 |
| 域名正确，未知签发者 | 1 | 0 | TLS 失败，不重试 |

每 10 秒采样一次。首尾间隔 60,032 ms，位置从 26 ms 增至 60,112 ms，视频渲染计数增加 1,423，音频输出缓冲计数增加 2,835。丢帧计数为 0，首次就绪后未再次进入缓冲。三次前台画面采样中，将中央区域缩放为 90 × 160 灰度图，相邻采样灰度差超过 8 的像素分别有 2,851 和 3,014 个。未保留截图。代理收到并关闭一条连接，结束时无活动连接或代理错误。已卸载独立测试包并清理本次端口映射。

本次覆盖 Android 原生调试包的系统信任链与播放。外网 DNS 和跨网拉流、Flutter 发布包、电视、实际听感仍需独立验证。发布清单保留部分实现状态。

[采样数据及构建指纹](evidence/2026-12-17-android-cph2065/rtmps-system.json) · [复测步骤](../../../tool/rtmp_acceptance/README.md#android-system-trust-on-a-physical-device)
