# Apple RTMP 验收复跑

在播放器示例的独立验收副本中，将 `rtmp_peer_errors_test.dart` 放入 `integration_test/`，与仓库的 `rtmp_playback_test.dart` 同目录。测试使用公开 Player API、挂载的视频视图和受控的 H.264/AAC 流。Mac 和手机上的媒体与控制连接均使用回环地址。

## 握手失败与播放中断

按仓库 [RTMP 工具说明](../../../../../tool/rtmp_acceptance/README.md) 准备固定版本的 MediaMTX。在示例目录用该工具启动以下测试命令。

```sh
flutter test --no-pub --reporter expanded -d macos integration_test/rtmp_peer_errors_test.dart
```

第二种对端使用本目录的 `ffmpeg_peer.py`。在仓库根目录运行，参数依次为回执输出文件和测试命令。下面的示例约定 `EXAMPLE_COPY` 指向验收副本。

```sh
python3 docs/superpowers/reports/evidence/2026-12-02-apple-rtmp/ffmpeg_peer.py \
  /tmp/apple-ffmpeg-peer.json sh -c \
  'cd "$EXAMPLE_COPY" && flutter test --no-pub --reporter expanded -d macos integration_test/rtmp_peer_errors_test.dart'
```

两种对端按顺序运行，分别保存 Flutter 回执和对端连接计数。FFmpeg 给每个新读者建立独立的 RTMP 监听器。握手负例由前置代理直接断开，后续五次媒体连接均进入 FFmpeg。每轮结束时，代理与对端的活跃连接数都应归零，各自累计接受与关闭的连接数应相等。

iPhone 使用独立开发签名的 Release 测试包。沿用[真机回环转发入口](../2026-12-01-apple-live-errors/physical_rtmp_test.dart)，将注册的测试替换为本轮入口，收集两个具名用例的结果和 `ERR06_` 标记。[USB 驱动](../2026-12-01-apple-live-errors/usb_rtmp_fixture.py) 的 `--device` 参数使用配对设备的**硬件 UDID**。运行前确认独立包未安装，运行后卸载并复查。

## 十分钟单连接播放

在同一受控 MediaMTX 对端下，将 Flutter 入口换为示例已有的 `integration_test/rtmp_sustained_playback_test.dart`。逐平台运行即可复现。iPhone 端须同步延长 USB 驱动的应用等待时间，本轮设为 810 秒。并行运行时，为每台设备单独创建媒体代理和控制端点，以便独立核对各自的连接计数。采样从首帧后开始，到十分钟后停止，播放器回到空闲，对端活跃读者归零。

## RTMPS 系统证书校验

将 `rtmps_trust_test.dart` 放入同一验收副本的 `integration_test/`。在仓库根目录用 `tls_peer.py` 启动测试，参数格式与 `ffmpeg_peer.py` 相同。该脚本调用 OpenSSL 在临时目录中生成有效期一天、匹配回环地址的自签证书，退出时清理证书和密钥。两端沿用系统信任设置。核对服务端恰好收到一次 TLS ClientHello、握手未完成，并核对客户端返回不可重试的 `network.rtmp_tls_failed`、没有建立播放会话。
