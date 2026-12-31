# Android Dolby Vision L10 目标显示参数与 L8 匹配

2026-12-31，基于 `0d28b29b`。CAP-DV-MAP 仍为 `external_missing`。本轮完成离线元数据匹配。没有连接真机、请求许可、更新 JNI 产物或改变正式播放路由。上次发布候选的验收结论不自动迁移到这批包内源码。

## 目标和调色的关系

[目标参数](../../../packages/yl_player_android/android/src/main/cpp/YlDolbyTargets.h)保留目标编号、黑位和峰值的 12 位 PQ 码、原色索引、RGB 与白点的八个 xy 坐标码，以及本帧是否继承目标。目标显示器编号与原色索引分开处理。L10 只声明自定义目标，内置目标编号不允许被 L10 覆盖。短格式使用预定义原色，长格式使用索引 255 和显式坐标。依据见 [libdovi L10 结构和约束](https://github.com/quietvoid/dovi_tool/blob/main/dolby_vision/src/rpu/extension_metadata/blocks/level10.rs)及[原色索引和量化方式](https://github.com/quietvoid/dovi_tool/blob/main/dolby_vision/src/rpu/extension_metadata/primaries.rs)。

| L10 格式 | 当前可匹配范围 |
| --- | --- |
| 5 字节 | 原色索引 0 至 5，依次为 P3 D65、BT.709、BT.2020、SMPTE-C、BT.470 BG、影院 P3。从 libavutil 读取坐标，按 32767 量化。其他预定义色域不自动替换。 |
| 21 字节 | 按 FFmpeg 的有符号分子和分母 32767 读取。只匹配可用的物理显示色度，要求三角形非退化且白点在内部。负坐标和不可用的目标返回不支持。 |

[逐帧处理](../../../packages/yl_player_android/android/src/main/cpp/YlDolbyTrims.h)最多保留四个 L10。完整记录核对同一帧 RPU 的长度、编号、PQ 码、原色索引和显式坐标。压缩记录读取解码器已解析的静态目标，拒绝在压缩记录内重新声明 L10。没有第二组扩展块的压缩帧也可以继承目标。静态参数的历史由 FFmpeg 维护，模块不按相邻显示帧猜测，也不独立认证继承来源。[FFmpeg 9.0.1 静态块分类](https://github.com/FFmpeg/FFmpeg/blob/n9.0.1/libavcodec/dovi_rpu.h)与[解码流程](https://github.com/FFmpeg/FFmpeg/blob/n9.0.1/libavcodec/dovi_rpudec.c)。

- `displayTarget(index)` 查询本帧目标，即使本帧只有目标、没有调色，也能区分 `kTargetsOnly` 和空记录。
- `matchDisplay(profile, index)` 精确比较黑位、峰值和所有色度坐标，只返回同编号的当前帧 L8。省略编号时要求参数唯一。多目标歧义、编号不符或缺少 L8 均无匹配结果，不按块顺序、邻近亮度或 L2 回退。
- 重复编号、非法 PQ 范围、原始块与解码值不符均拒绝整组，避免暴露部分结果。合法但超出本轮实现范围的显示参数不会扩大播放支持集合。

## 定向验证

[合成测试](../../../packages/yl_player_android/tool/android_ffmpeg/check_dolby_targets.py)以[既有合成 RPU](evidence/2026-10-29-p07-compressed-cm4/raw-rpus.bin.gz)为输入，仅在校验过的测试数据上替换第 4、8 号解码包的色域，重新写入校验和并封装到 12 帧 HEVC。目标编号 3、黑位 7、峰值 3079 始终相同。预期继承来源取自原始解码轨迹，预定义色度用独立的有理数计算。没有重播 Sol Levante、旧版像素重建或全量 L2/L8 用例。

[12 帧数值记录](evidence/2026-12-31-android-dv-targets/targets.txt)均与预期一致。每行依次为 PTS、编号、黑位、峰值、原色索引、继承标记、八个 xy 码和匹配到的 L8 裁切码。`absent` 表示没有 L10，`none` 表示有目标而没有对应的调色。

| 结果 | 帧数 | PTS，时基 1/12288 |
| --- | ---: | --- |
| 仅有 L10 目标 | 3 | 0、8192、16384 |
| 继承 L10，匹配 L8 的 3 号目标 | 3 | 4096、6144、14336 |
| 没有 L10，未沿用旧目标 | 6 | 2048、10240、12288、18432、20480、22528 |

例如 PTS 6144 的帧继承了解码包 4 的自定义色度。该包对应 PTS 8192，比使用它的帧更晚显示。按显示顺序套用上帧的 P3 D65 会选错目标。

[原生边界测试](../../../packages/yl_player_android/tool/android_ffmpeg/test_dolby_trims.cpp)覆盖六种短格式色域、长格式坐标、同参数多目标、不同白点、单码偏差、重复和缺失、错误长度、原色冲突及不合法的显示几何。额外只运行 `--inherited-targets` 验证无第二组扩展块的继承与压缩记录违规重写。Clang ASan、UBSan 未报错。主机 FFmpeg 9.0.2，最终[探针](../../../packages/yl_player_android/tool/android_ffmpeg/probe_dolby_trims.cpp)使用 NDK 28.2.13676358、API 24 和项目缓存的 FFmpeg 9.0.1 静态库成功链接 arm64-v8a、armeabi-v7a、x86_64，未执行 Android 二进制。

## 复现及剩余条件

从仓库根目录执行，依赖 C++17、Python 3、pkg-config、FFmpeg 开发库及带 libx265 的 ffmpeg。只运行 L10 新用例。

```sh
python3 -B packages/yl_player_android/tool/android_ffmpeg/check_dolby_targets.py
shasum -a 256 -c docs/superpowers/reports/evidence/2026-12-31-android-dv-targets/SHA256SUMS
```

尚未测量真实屏幕、匹配内置目标、实现目标亮度映射或把创作调色应用到像素。[画质验收](../specs/2026-09-26-dolby-mapping-contract.md)仍需同源独立目标帧、目标配置和事先冻结的容差。
