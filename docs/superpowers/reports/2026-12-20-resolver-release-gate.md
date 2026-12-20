# 脚本解析器交付和 CI 漏检复核

基于 `0bef757f`，产品源码清单仍为 `407314b5`。本次修改独立消费端、验证工具和工作流。原有 41 行验收保持有效，61 行仍待验收。[构建和受控故障回执](evidence/2026-12-20-resolver-release-gate/verification.json)记录了工具、产物和解析库的 SHA-256。

## Android 可选解析器

原独立消费端只依赖播放器，Release 检查只见到 9 个共享库。现在该测试应用显式依赖解析器，在 Dart 入口调用只返回固定地址的脚本并释放解析器。播放器自身的依赖没有变化。独立应用经 AOT 编译，本轮没有在 Android 上启动。

在 macOS arm64 使用 JDK 17、compileSdk 36、minSdk 24、bundletool 1.18.3。Flutter 3.44.0 跑通 `sh tool/check_consumers.sh --android-only`。Flutter 3.50.0 构建同一消费端，两套产物都用最终版检查器复核。

| 项目 | 两次构建各自的结果 |
| --- | --- |
| R8 Release APK | 核对 25 个 JNI 方法、回调、12 个 ELF 和 16 KiB 对齐 |
| 解析器 | arm64-v8a、armeabi-v7a、x86_64 各核对 8 个 Dart 绑定对应的已定义动态函数 |
| AAB 与分包 | APK 和 AAB 的三份解析库按架构同哈希。API 24、29、32 三组主包均有正确映射，9 个 ABI 分包逐个比对库载荷 |

在构建副本上分别制造单个错误，保留其余文件。APK 改写后重新对齐。以下三个副本在旧检查器均通过，新检查器均拒绝。未观察到正常产物自身带有这些错误。

| 受控输入 | 拒绝原因 |
| --- | --- |
| 3.44.0 APK | x86_64 的 `yl_js_cancel` 改名后缺失 |
| 3.50.0 AAB | 仅把 base 模块的 `android_x64` 改为 `android_x86` |
| 3.44.0 分包集合 | 仅 API 32 主包的 `android_arm64` 映射失效 |

## 自动回归

- macOS 基础检查从仅运行构建钩子测试扩展到解析器全部测试和两个 C 测试程序。两版 Flutter 分别通过 66 项。原生运行时通过 183 项、清理通过 438 项，60 对上下文和运行时均已释放。
- 在临时 Git 仓库执行工作流的选择脚本与本地快速检查。修复前，中文路径和文件移出包目录均漏选，四个选择标记分别为空或非法时汇总也会放行。现比较基准和目标两棵树，分别识别移出、移入，覆盖带引号的路径和回退到旧提交。纯文档变更仍跳过原生检查。
- `python3 -B tool/test_consumers.py` 通过 36 项。`python3 -B -m unittest tool.test_player_v2_gate tool.test_ci_playback_shards tool.test_pub_archive` 通过 26 项。固定版本 Dart 分析独立应用入口和解析器均无问题，公共接口检查通过。

## 未覆盖范围

CAP-JS 仍需恢复九份与冻结哈希一致的原始脚本，在三端验证受控执行及媒体交接。RELEASE-CONSUMERS 仍需正式宿主和签名产物等验证。RELEASE-CI 仍需在待发布提交上取得托管任务和完整发布检查结果。本次未使用真机、发布签名或远程 CI。
