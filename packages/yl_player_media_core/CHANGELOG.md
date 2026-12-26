## 0.3.0-dev.9

- Preserve the macOS framework layout for Release signing with SwiftPM and CocoaPods after Pub installation.

## 0.3.0-dev.8

- Update the packaged Apple FFmpeg bridge to the reproducible Xcode 27.2 build.

## 0.3.0-dev.7

- Synchronize the package with the `0.3.0-dev.7` release.

## 0.3.0-dev.6

- Match Apple transport security exceptions for equivalent IP address literals, including IPv4-mapped IPv6 addresses.

## 0.3.0-dev.5

- Add the minimum iOS version to the device and simulator FFmpeg framework bundle metadata.
- Verify framework deployment metadata alongside binary deployment targets and update artifact provenance.

## 0.3.0-dev.4

- Synchronize package versions and internal dependencies at 0.3.0-dev.4.
- Preserve upstream HTTP status and typed native network failure details.

## 0.3.0-dev.3

- Synchronize package versions and internal dependencies at 0.3.0-dev.3.
- 收窄 RTMP、HTTP 解析和环形缓冲内部实现的可见性，保留跨模块输入契约。
- 为播放器与独立交付提供共享请求头准入，保留水平 Tab 和凭据来源隔离。

## 0.3.0-dev.1

- Extract the shared Apple native media input core and FFmpeg bridge ownership.
