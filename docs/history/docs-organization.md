# 文档按源码目录拆分与规范化

2026-12-10 完成，两个相关轮次。

## 注释与文档规范化

按 `AGENTS.md` 第 6 节注释与文档规范整理：

- `src/ui/winui3/theme.zig:12`：注释 `/// What the user asked for in the settings page.`
  改写为 `/// The theme the user selects on the settings page.`（代码注释不得出现用户要求）。
- 全仓扫描代码注释：其余注释只描述当前行为与设计取舍，未发现提及用户要求的表述。
- `docs/overview.md` 全面更新，仅记录用法：
  - 修正过时事实：`jsonz` 是唯一外部依赖；Java 探测读 `release` 元数据（不再逐个跑
    `-version`）；单元测试总数描述改为“核心 + UI”。
  - 删除按规范不允许的叙述：历史行为对比（“之前每帧解析一次”、“旧版 `ID2D1HwndRenderTarget`
    那次 +68 MiB”、`resizeToDesignSize` 的挪动过程）。
  - 补充缺失内容：`--launch` 命令行参数；`platform/win/mft.zig`、`hybrid_painter.zig`、
    `ui/winui3/anim.zig`、`l10n.zig` 的架构条目；「NTFS MFT 深度搜索」一节
    （只读、固定缓冲、候选上限、协作取消、release 校验、并入检测结果）；
    数据位置改为 `%LOCALAPPDATA%\EzMinecraftLauncher\` 与 portable 模式
    （可执行文件名含 `portable` 时用 `<exe 目录>\data\`）；已知限制补充 Java 发现范围与
    MFT 的卷类型限制。

## 文档按源码目录拆分

按 `AGENTS.md` 第 6 节规定的 `docs\` 层级（`core\`、`ui\`、`linux\`、`win\`、`overview.md`）
把各模块用法拆分到对应文件夹，每篇详述该目录内文件的用法：

- `docs/core/`：base.md（io/io_fs/win_fs/logging）、storage.md（paths/config/instances）、
  net.md（http/http_meta/mirror/download/scheduler/win_http）、game.md
  （version/assets/natives/runtime）、java.md、auth.md、launch.md（args/launch/pipeline）。
- `docs/ui/`：winui3.md（总览）+ tokens.md、theme.md、anim.md、widgets.md、
  shell.md、text_field.md、logfmt.md、l10n.md。
- `docs/win/`：platform.md（总览）+ win32.md、host.md、dcomp.md、d2d.md、
  hybrid_painter.md、system.md、mft.md。
- `docs/linux/root.md`：非 Windows 占位后端。
- `docs/overview.md` 精简为总览：架构树带各分文档链接、命令行、页面、
  Java 三条路径概要、数据位置、已知限制；细节全部指向分文档。
- 各分文档均基于源码核对过的 API 签名编写，仅记录用法。

验证：`zig fmt --check`、`zig build test`、`zig build` 全部通过。
