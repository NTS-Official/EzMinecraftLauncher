# 启动器的 Windows 页面

启动器的 `winui` 模块负责组装页面和执行命令，[fluent 控件库](fluent.md) 负责绘制和交互规则。页面代码用 `@import("fluent")` 取得控件，不从控件目录导入单个文件。

| 文件 | 用途 |
| --- | --- |
| [shell.zig](shell.md) | 导航项与页面对应关系、历史、输入分发、页面绘制与业务操作 |
| [layout.zig](../../src/ui/winui3/layout.zig) | 设置卡片分栏、版本与实例的列表和详情布局 |
| [logfmt.zig](logfmt.md) | 日志时间戳解析 |
| [l10n.zig](l10n.md) | 界面和命令行中英文文案 |

调整页面结构时改 `layout.zig` 与相应页面的绘制函数；替换整个外壳可从[独立示例](../../src/ui/examples/fluent.zig)开始，沿用 `fluent` 的导航、边界、输入和动效。标题栏图标由应用传入。

日志环形缓冲、实例列表和 Java 运行时枚举按需加载。非 Windows 平台见 [linux/root](../linux/root.md)。
