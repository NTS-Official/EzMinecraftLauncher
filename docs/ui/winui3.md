# 启动器的 Windows 页面

```zig
const ui = @import("winui");
try ui.shell.run(allocator, .{});
```

[操作说明](shell.md) · [Fluent 公共模块](fluent.md) · [Windows 绘制](../win/renderer.md)

`winui` 通过 `@import("fluent")` 使用控件，通过 `@import("emcl")` 调用现有核心接口。`build.zig` 从包清单向“关于”页提供 `identity.version`。非 Windows 平台见 [linux/root](../linux/root.md)。

| `src/ui/winui3/` | 用途 |
| --- | --- |
| `root.zig`、`shell.zig`、`model.zig` | 模块入口、窗口消息与命令、每个窗口的选择、输入、焦点、滚动及动画状态 |
| `layout.zig`、`components.zig` | 880 DIP 单列、启动坞、可见行；设置卡、展开区、页内标签、提示条及命中区域 |
| `pages.zig`、`stage.zig` | 页头与内容布局，启动、管理、设置和关于；启动阶段、节点与进度绘制 |
| `files.zig`、`external.zig` | 按需读取实例文件、选择和关联外部游戏目录；任务通过窗口消息返回 |
| `library.zig`、`catalog.zig` | 下载和离线账户列表；后台获取远程版本目录，刷新失败时保留上次成功的列表 |
| `debug_page.zig`、[logfmt.zig](logfmt.md) | 实例 JVM、日志面板、转储入口、Java 扫描、启动默认值和时间戳解析 |
| `overlays.zig`、`dialogs.zig` | 下拉框、右键菜单、通用确认与编辑弹窗、单项复制弹窗及其焦点范围 |
| `bindings.zig`、`profiles.zig`、`clipboard.zig` | 核心调用、后台任务状态、实例字段、账户写入、系统 Unicode 剪贴板 |
| [l10n.zig](l10n.md)、`surface_test.zig` | 中英文文案，WARP 布局、命中和像素测试 |

`paintContent` 逐帧复用命中列表，按绘制顺序登记控件；切页时旧页不收输入，模态弹窗接管键盘和指针。版本长列表只为可见行绘制内容。首次打开调试页或带日志转发启动游戏时分配日志环形缓冲；自动模式在有目标版本时加载 Java 候选，切换实例复用结果；空库或手选路径可等到打开选择器时再枚举。

窗口静止且没有后台任务或定时事件时用 `GetMessageW` 休眠。动画依靠 `Present(1, 0)` 同步，进度变化、光标闪烁和提示到期单独触发刷新。用 `zig build test` 运行页面、控件、渲染和核心测试；`zig build test-ui` 只运行独立控件和示例测试。
