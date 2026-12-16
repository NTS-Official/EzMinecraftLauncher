# PROCESS

## Java 版窗口与实例管理（2026-12-15）

已接入外部实例、存档备份、模组启停、文件浏览、配置交换、窗口分辨率、日志转发、JVM 诊断、托盘和隐藏窗口。361 项测试通过。硬件版主页空闲私有工作集 34.65 MiB，切页返回 34.80 MiB。

[操作说明](docs/ui/shell.md) · [验证记录](docs/history/java-local-ui.md)

## Windows 基岩版命令行（2026-12-15）

已支持按渠道查询和启动系统注册的基岩版。正式版包 1.26.7003.0 实测出现游戏窗口并正常退出。Preview 只测了未安装提示。ReleaseSmall 构建通过，335 项测试通过。

[用法和实测](docs/history/bedrock.md) · [平台接口](docs/win/platform.md)

## Windows 原版 1.0～26.x（2026-12-15）

下载页、本地核心、实例和命令行已接入两代版本配置、旧资源目录和本地库。切换实例会重新匹配 Java，缺少运行时可以直接下载。校验修复不需要 Java 或账户。

本次检查 104 个正式版、35 份资源索引和 6 份 Java 组件清单，实测 8 个版本进入主菜单。329 项离线测试通过。老版本关闭超时详见记录。

[版本验证记录](docs/history/vanilla-versions.md) · [界面操作](docs/ui/shell.md) · [命令行](docs/overview.md#命令行)

## Windows 硬件版空闲内存（2026-12-15）

D3D11 硬件设备优先限制额外工作线程。Intel UHD 上，ReleaseSmall 前台空主页 30 秒私有工作集中位数从 46.53 MB 降到 35.95 MB，切页后回到主页为 38.82 MB。默认版和 WARP 版构建通过，298 项测试全部通过。

[设备选择](docs/win/host.md#composition) · [内存与动画实测](docs/history/d3d11-hardware-memory.md)

## Windows 标题栏（2026-12-15）

主导航切页后可逐页返回。首次打开窗口或历史耗尽时隐藏返回键，标题栏自动补齐空位。已修复窗口最大化时顶部出现白线的问题。Zig 0.17.1 构建通过，298 项测试全部通过。

[导航操作](docs/ui/shell.md#导航与快捷键) · [标题栏修复记录](docs/history/title-bar.md)

## Windows 七页界面（2026-12-14 至 2026-12-15）

已完成七页导航、启动舞台、管理和下载标签、离线账户、调试面板、设置及关于页。名称、内存、Java、资源校验和 JVM 参数支持单项复制到其他实例。核心代码、数据目录和持久化格式保持原样。

Zig 0.17.1：默认构建 12/12 步，测试 20/20 步，新缓存重跑 297/297 项通过。WARP 覆盖 100%、125%、150% 缩放，另在 144 DPI 硬件窗口检查了最小尺寸、最大化、最小化、还原和关闭。

[页面用法和待接入入口](docs/ui/shell.md) · [UI 模块](docs/ui/winui3.md) · [文件清单和验证范围](docs/history/seven-pages.md) · [控件与导航历史](docs/history/fluent-navigation.md)
