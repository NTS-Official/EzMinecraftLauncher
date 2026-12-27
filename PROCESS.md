# PROCESS

## GitHub Actions 分平台构建与自动发版（2026-12-26）

Windows 和 Linux 独立测试、构建并上传 x86_64 压缩包。推送与 `build.zig.zon` 版本一致的 `v*` 标签后，Release 并行调用两端工作流，检查包内文件并发布压缩包和 `SHA256SUMS`。预发布版本自动标记为 Pre-release。

三份工作流通过 actionlint。Linux 13 项测试和解包后的 Xvfb 图形检查通过。PowerShell 已用现有 Windows 程序验证打包。正式版、预发布和失败分支已在本地模拟。Windows 原生构建、托管运行器和真实发布尚未实测。

[构建、下载与发版](docs/overview.md#github-actions-构建与发布) · [验证记录](docs/history/github-actions.md)

## Linux Tokamak 七页交互预览（2026-12-26）

已接入七页导航、响应式实例列表和详情、账户编辑、模拟下载和启动、调试、主题及键盘操作。默认打开交互预览，`--demo` 保留三层样例。示例数据只存在内存中。

已修复 Wayland 分数缩放启动及切换缩放时画面裁切的问题。尺寸变化后补绘一次，静止后等待事件。Zig 0.17.1 的 13 项 Linux 测试及标准、实验、仅 KDE 协议、禁用 KWin 四种构建通过。

QEMU/KVM 中三套 KWin Wayland 环境共 6 次 `--check` 及 5 组可见窗口最大化、还原和关闭检查通过。KWin 6.8.4 和 6.6.4 均通过两栏模糊开关、100%～200% 动态缩放和焦点切回后的配色检查。6.8.4 另验证了系统字号切换和空闲停绘。6.6.4 接收 Contrast v2 Frost 请求，单独切换 Frost 未测得像素差异。

Tokamak KWin 6.8.80 上，实验版的 `focusveil` 窗口外衰减随焦点切换，最大化还原后恢复。标准版未绑定私有协议。WSLg 已覆盖 Wayland、XWayland 和 llvmpipe 回退。桌面合成检查使用虚拟输出，未覆盖完整 Plasma 登录会话或实体多屏热插拔。

[操作和构建](docs/linux/root.md) · [验证范围及性能](docs/history/linux-tokamak.md)

## Linux OpenGL 预览（2026-12-26）

独立 Breeze 风格预览已在 WSLg 上完成验证。Wayland 和 XWayland 均通过四点像素回读，XWayland 可见窗口通过横竖缩放、窗口关闭和快速按下 Escape 退出测试。新增 `run-linux-gl` 从构建缓存直接运行，修复了同一批事件中按下和松开 Escape 时漏掉按键的问题。

Zig 0.17.1 格式检查、Linux 两项单元测试、`debug` 和 `small` 预览构建均通过。本机使用临时运行库和 Linux 文件系统下的安装目录。预览独立于启动器页面。

[构建与运行](docs/linux/root.md#构建和运行-opengl-预览) · [窗口、像素和内存实测](docs/history/linux-ui.md)

## WSLg 窗口验证（2026-12-26）

openSUSE Tumbleweed 下已通过 WSLg 显示 480 × 180 的 Ghostscript 测试窗口，回读确认了图形和文字，窗口正常关闭。Wayland 连接往返成功。启动器入口仍未接入 Linux 预览程序。

[复现命令](docs/linux/root.md#在-wslg-上验证窗口) · [验证记录](docs/history/wslg.md)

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
