# Android Dolby Vision 单层信号重建

2026-12-31，基于 `adbf6a3e`。CAP-DV-MAP 保持 `external_missing`。本轮开发了单层信号重建和离线验算工具。没有接入播放路由、替换 JNI 产物、连接真机或申请外部服务。新增文件改变了 packages 源码清单，上一轮候选的 29/33 仍属原版本。

## 算术范围

[原生重建模块](../../../packages/yl_player_android/android/src/main/cpp/YlDolbyReconstruction.h)从同一张 HEVC 解码帧读取 10 位 4:2:0 平面与 FFmpeg 合并后的 RPU 元数据。每帧独立准备变换，输出与输入同尺寸的浮点线性 BT.2020 RGB，1.0 表示 100 cd/m²。负分量保留给后续处理。调用方必须同时保留原始帧、PTS 和显示管理块。

- 限定 Profile 5、8.1、8.4 的已知单层配置和未压缩 DM，区分 left 和 topleft，双线性插值在边缘重复最近样点。无法确认的色度位置、增强层、有效残差和未实现的重采样均拒绝。缺帧元数据和无效结构单独返回错误。
- 采样值和节点统一按 1024 缩放。先按每个通道首尾节点限幅，再对同一组输入求一次或二次多项式、最高三阶 MMR，输出限制到 [0,1]。随后应用 RPU 偏移、非线性矩阵、逆 PQ、线性矩阵和 LMS 到 BT.2020 变换。算法依据见 [libplacebo 的 FFmpeg 数据转换](https://github.com/haasn/libplacebo/blob/master/src/include/libplacebo/utils/libav_internal.h)和[色彩着色器](https://github.com/haasn/libplacebo/blob/master/src/shaders/colorspace.c)。
- 测试只检查 L1、L2 存在及整块元数据在重建前后 CRC 不变。没有执行创作调色、目标亮度映射或输出信令。返回重建成功不能作为完整 DV 播放能力。

## 本轮新增验证

使用 [Sol Levante 的三份 1080p24 文件及来源哈希](evidence/2026-12-30-android-dv-reference/sources.json)，原作 Netflix, Inc.，Dolby, Inc. 修改，采用 [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)。本轮仅保存计算统计，不分发画面。未复测上轮 XML、转场对齐或设备拒播。

[原生探针](../../../packages/yl_player_android/tool/android_ffmpeg/probe_dolby_reconstruction.cpp)从流首按解码顺序送包，按输出帧 PTS 核对第 718、719、1069、1070 帧，时基 1/24000，每帧 1000 刻度。每份片源覆盖两次场景刷新前后，合计 12 帧，24,883,200 像素全部得到有限输出。每帧 5 个 DM 扩展块。全帧只检查范围与有限性，逐点核对范围见下文。

[Python 对照计算](../../../packages/yl_player_android/tool/android_ffmpeg/check_dolby_reconstruction.py)读取 ffprobe 有理数和整数系数，复用上次缓存的 10 位原始帧，以显式幂和、独立四邻插值及矩阵展开计算。每帧 196 个位置，额外检查 1 个越界样点，共 2,353 个位置、7,059 个分量。Float32 与九位有效数字文本的算术判断采用绝对误差 1e-8 或相对误差 1e-7。最大绝对误差 3.682e-6，符合相对误差要求。[逐帧范围和抽样误差](evidence/2026-12-31-android-dv-reconstruction/arithmetic.txt)使用线性单位。两边共享 FFmpeg 解码和变换模型，这些容差只验证实现一致性。

**越界修复。** P8.4 第 718 帧的 (672, 247) 输入为 (979, 619.5, 468)，亮度节点范围 [100, 934]。初版直接外推，蓝分量达到 100.002419，常规抽样没有覆盖。按节点限幅后该分量为 72.7003632，此点已加入对照。依据现有原始帧与节点范围，只重新重建 P5 前两帧及 P8.4 四帧。P5 后两帧和 P8.1 四帧未越界，沿用首次输出。该差异不代表已取得目标显示亮度真值。

- 主机 FFmpeg 9.0.2。合成测试在 Clang ASan、UBSan 下通过，覆盖 0.5 PQ 灰阶、节点相等时选择右段、交叉项、上下限、色度位置和边缘、异常布局、损坏曲线以及不支持配置。拒绝路径检查输出缓冲区哨兵。
- Android NDK 28.2.13676358、API 24 和已缓存的 FFmpeg 9.0.1 静态库，探针分别编译链接到 arm64-v8a、armeabi-v7a、x86_64。使用 C++17、-O2、-Wall、-Wextra、-Werror，关闭异常与 RTTI。未在 Android 运行这些二进制。

## 复现

从仓库根目录运行。需要 C++17、pkg-config 和 FFmpeg 开发头文件。首条命令只做合成检查。完整检查另需 Python 3、ffmpeg、ffprobe 和校验通过的 p5.mp4、p81.mp4、p84.mp4，将重新提取原始样点。此次分步调用探针、ffprobe 和 Python 核对程序，完整脚本只另外检查了语法、哈希和选帧逻辑。

```sh
bash packages/yl_player_android/tool/android_ffmpeg/test_dolby_reconstruction.sh
bash packages/yl_player_android/tool/android_ffmpeg/test_dolby_reconstruction.sh build/android-dv-reference-1230
shasum -a 256 -c docs/superpowers/reports/evidence/2026-12-31-android-dv-reconstruction/SHA256SUMS
```

[映射契约](../specs/2026-09-26-dolby-mapping-contract.md)仍要求同源独立目标帧、显示参数、预先冻结的画质容差以及实际显示管理实现。双层 FEL、真实外接信号、设备帧率和功耗不在本轮覆盖范围。
