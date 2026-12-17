# ProcessGreat 1.0.2 正式版

**作者** [W1lsp0](https://github.com/W1lsp0)

ProcessGreat 将应用线程分配与 CPU / GPU 动态限频整合到一个 Android 模块中。支持 ARM 和 ARM64。

从 [GitHub Releases](https://github.com/W1lsp0/ProcessGreat/releases) 下载以 `ProcessGreat_v` 开头的模块 ZIP。GitHub 自动生成的源码压缩包无法直接刷入。

下载并解压项目源码后，打开 [离线演示](preview/index.html)，选择「示例游戏 → 使用普通 APP 模板 → 确认写入」。回到应用列表或规则列表检查分类，再刷新页面。预览使用示例数据，线程分类存放在浏览器会话中。限频页展示模拟数据，不会读写手机。

## 合并内容

- 本版源码在 `module/`，模块 ID 为 `ProcessGreat`。入口 `service.sh` 管理 AppOpt 和动态限频服务，`post-fs-data.sh` 处理开机频率。沿用原项目 ARM 和 ARM64 二进制。
- 在模块管理器的 WebUI 顶部切换「线程优化」与「动态限频」。普通 APP 和游戏模板同时更新线程规则与应用分类，手动选择优先于名称识别。单独修改分类标签不改绑核。限频游戏白名单单独维护。
- 保存规则先校验临时文件，再替换正式文件。分类写入失败时显示提示。保留手动备份入口，关闭自动备份。GPU 显示以 Hz 换算为 MHz，不改硬件目标。

## 安装与配置迁移

首次安装会尝试从旧模块目录读取现有配置，升级合并版时优先读取自身配置。请保留旧目录直到迁移完成。两个旧模块应在合并版首次启动前停用。对应旧模块仍启用时，合并版跳过该服务，避免重复运行。合并版不会自动删除或停用原模块。

合并版使用新的目录 `/data/adb/modules/ProcessGreat/` 和该目录内的 applist.conf。之前手动设置的其他规则文件路径不会自动沿用。请使用模块管理器 WebUI，原生程序自带的本地网页仍来自上游二进制。实际调度、GPU 可用档位及功耗需真机验证。

## 本地构建与验证

在项目根目录运行 `python build.py` 可重新生成安装包、校验和及离线预览。运行 `python tests/install.py` 模拟合并安装与旧配置迁移，`python tests/regression.py` 检查原模块逻辑。使用已安装 playwright-core 和 Chrome 的 Node 环境运行 `node tests/ui.cjs` 和 `node tests/layout.cjs` 检查分类、重载、写入失败及页面切换。

## 致谢

ProcessGreat 基于 AppOpt 线程优化和 JZzz 动态限频模块整合开发。感谢上游作者 JZzz、Suto、aakkll 和 OSAKOo。
