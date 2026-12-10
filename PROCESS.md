# PROCESS

进度记录：每轮更改完成后在此追加一节（日期、内容、验证）。

## 2026-12-10 DPI 感知清单、指示条 DIP 几何与齿轮按压

- `build.zig`：固定 `exe.use_llvm = true`。自托管（`-fno-llvm`）后端会静默跳过
  `addWin32ResourceFile`，exe 中缺失 RT_MANIFEST，进程按 DPI 不感知运行，
  Windows 位图拉伸窗口，150% 缩放下界面发虚。
- `src/platform/win/app.manifest`：`assemblyIdentity` 版本补成四段 `0.1.0.0`；
  三段版本会让 SxS 拒绝加载，进程报并行配置错误后直接退出。
- `src/ui/winui3/shell.zig`：指示条锚点从像素换成 DIP 中心，绘制时扣除
  8 DIP 半高，飞行与静止都对齐行中心；齿轮改为按下 `-20°`、松开 `360°`
  的状态机（`gear_pressed` / `gear_press_start_ms` / `gear_spin_start_ms`、
  `beginGearPress` / `beginGearSpin`）。
- 文档：`docs/win/platform.md` 记录构建后端与资源嵌入限制，`docs/ui/anim.md`
  补充指示条单位与齿轮状态机，`docs/history/ui-animation.md` 记录修正过程。
- 验证：`zig fmt --check`、`zig build`、`zig build test`（44/44）、
  `zig build -Dhybrid=true -Doptimize=Debug` 全部通过；启动日志确认
  `DPI=144 scale=1.50`（修复前为 96/1.00）；视觉核对待维护者运行确认。

## 2026-12-10 UI 动效按 WinUI 源码 1:1 复刻

- `src/platform/win/d2d.zig`、`src/platform/win/hybrid_painter.zig`：新增 `Point`、
  `pushOpacity`/`popOpacity`、`fillContours`（D2D 走 `ID2D1Layer`，混合走预乘快照回混 +
  偶奇扫描线）。
- `src/ui/winui3/anim.zig`：曲线精度修正；新增 `Ease`/`Keyframe`/`Track`/`curved`/`stepped`、
  `Mode`，以及 indicator/page/pane/popup/scrollbar/toggle/progress_ring/progress_bar/
  icon.hamburger/icon.gear 具名规格。
- `src/ui/winui3/shell.zig`：指示条双视觉、页面进出场（旧页隔断命中）、SplitView 窗格
  200/100ms、飞出层 50 DIP 位移、汉堡键三导轨按压回弹、齿轮 -20°→360°、滚动条自动
  展宽/收回、开关滑块尺寸补间、减少动态效果（`motion_mode` + `motionMs`）。
- `src/ui/winui3/widgets.zig`：`buttonIconBackground`、`toggleSwitch` 新签名
  （零时长位移 + `expand` 尺寸）、`scrollbar` 增加 `expand` 参数。
- 文档：`docs/ui/anim.md`、`docs/ui/shell.md`、`docs/ui/widgets.md`、
  `docs/win/d2d.md`、`docs/win/hybrid_painter.md` 同步；`docs/history/ui-animation.md`
  记录完成进度。
- 验证：`zig fmt --check`、`zig build`、`zig build test`（43/43）、
  `zig build -Dhybrid=true -Doptimize=Debug` 全部通过；视觉核对待维护者运行确认。

## 2026-12-10 文档按源码目录拆分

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

## 2026-12-10 注释与文档规范化

按 `AGENTS.md` 第 6 节注释与文档规范整理：

- `src/ui/winui3/theme.zig:12`：注释 `/// What the user asked for in the settings page.`
  改写为 `/// The theme the user selects on the settings page.`（代码注释不得出现用户要求）。
- 全仓扫描代码注释：其余注释只描述当前行为与设计取舍，未发现提及用户要求的表述。
- `docs/overview.md` 全面更新，仅记录用法：
  - 修正过时事实：`jsonz` 是唯一外部依赖；Java 探测读 `release` 元数据（不再逐个跑
    `-version`）；单元测试总数描述改为"核心 + UI"。
  - 删除按规范不允许的叙述：历史行为对比（"之前每帧解析一次"、"旧版 `ID2D1HwndRenderTarget`
    那次 +68 MiB"、`resizeToDesignSize` 的挪动过程）。
  - 补充缺失内容：`--launch` 命令行参数；`platform/win/mft.zig`、`hybrid_painter.zig`、
    `ui/winui3/anim.zig`、`l10n.zig` 的架构条目；「NTFS MFT 深度搜索」一节
    （只读、固定缓冲、候选上限、协作取消、release 校验、并入检测结果）；
    数据位置改为 `%LOCALAPPDATA%\EzMinecraftLauncher\` 与 portable 模式
    （可执行文件名含 `portable` 时用 `<exe 目录>\data\`）；已知限制补充 Java 发现范围与
    MFT 的卷类型限制。
- 验证：`zig fmt --check`、`zig build test`、`zig build` 全部通过（见下）。

## 2026-12-10 core 按职责分组重构

- `src/core` 全部文件 `git mv` 进 `base/ storage/ net/ game/ java/ auth/ launch/` 七个分组；
  组内相对 import 更新；`src/core/root.zig` 保持平面导出，`mcl.*` 公开 API 不变。
- `docs/overview.md` 的 core 目录树同步。
- 验证：157/157 单元测试、`zig fmt --check`、`zig build` 通过；`zig fmt` 顺带把
  `@intFromEnum` 统一为 0.17 的 `@backingInt`。

## 2026-12-03 Java 发现、MFT 深度搜索与 portable 存储

- Java 探测改为读 JRE/JDK `release` 元数据（`JAVA_VERSION`，兼容 `1.x`），常规发现限定为
  环境变量 → PATH → Program Files 有界扫描；候选按安装目录身份去重（真实路径解析）。
- 新增 `src/platform/win/mft.zig`：内存有界的只读 NTFS MFT 搜索（`FSCTL_ENUM_USN_DATA` +
  父目录 FRN 解析），供设置页手动触发，支持协作取消。
- 引入外部依赖 `jsonz` v0.11.0 替换全部 `std.json` 使用。
- 启动器数据目录默认 `%LOCALAPPDATA%\EzMinecraftLauncher`，可执行文件名含 `portable`
  时用 `<exe 目录>\data`。
- 验证：`zig fmt --check`、`zig build test`、`zig build` 通过。
