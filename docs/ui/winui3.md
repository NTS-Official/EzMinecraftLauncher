# ui/winui3

Direct2D 手绘的 WinUI 3 / Fluent 风格界面。所有文件都是纯数据 + 自由函数，
控件不持有渲染器（渲染器作为参数传入绘制函数）。

| 文件 | 用途 | 文档 |
| --- | --- | --- |
| tokens.zig | 设计令牌：颜色、字体、圆角、间距、动效 | [tokens.md](tokens.md) |
| theme.zig | 运行时主题（跟随系统 / 浅色 / 深色 + 强调色） | [theme.md](theme.md) |
| anim.zig | Fluent 动效时长与缓动曲线 | [anim.md](anim.md) |
| widgets.zig | 控件视觉：按钮、文本框、导航、开关、进度条等 | [widgets.md](widgets.md) |
| shell.zig | NavigationView 外壳与五个页面、全部交互状态 | [shell.md](shell.md) |
| text_field.zig | UTF-8 文本编辑缓冲（可直接单测） | [text_field.md](text_field.md) |
| logfmt.zig | 日志时间戳解析（可直接单测） | [logfmt.md](logfmt.md) |
| l10n.zig | 全部界面/命令行文案（zh_cn / en_us） | [l10n.md](l10n.md) |

非 Windows 平台由 `ui/gnome/` 提供占位模块根，见 [docs/linux/root.md](../linux/root.md)。

页面懒加载：只有主页在启动时构建；日志缓冲、实例列表、Java 运行时枚举、
版本 Java 要求、DirectWrite 字体格式都在首次使用时才加载（详见
[overview.md](../overview.md)）。
