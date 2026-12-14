# ui/winui3/shell.zig

`@import("winui")` 的启动器入口。控件与渲染目标的接法见 [fluent](fluent.md)。

```zig
const ui = @import("winui");
try ui.shell.run(allocator, .{});
```

## 页面

`Page` 枚举：`home`、`versions`、`instances`、`logs`、`settings`。
页面历史由 `history`（`ArrayListUnmanaged(Page)`）维护，返回按钮逐级回退。

| 页面 | 内容 |
| --- | --- |
| 主页 | 选版本、填用户名、启动/取消（游戏运行中变"结束游戏"），阶段与进度 |
| 版本 | 列出 `versions\` 下 26.x；启动、校验并修复、开新实例、打开版本目录；底部「远程版本」行可从 Mojang 目录安装最新正式版 |
| 实例 | 选择实例，编辑名称/内存/Java/资源校验/JVM 参数；复制、设为默认、删除 |
| 设置 | 外观（主题、语言、导航样式、交互音效）、账户、游戏（目录/内存/资源校验）、Java 运行时、日志与诊断 |
| 日志 | 启动与运行日志，可清空、自动滚动；UTC 记录按本地时区显示 |

## 关键状态

- `App`：目录、配置、日志、主题、当前页、语言（`config.properties.language` 的 `.system`
  经平台用户语言在启动时解析）、懒加载缓存（实例列表、日志缓冲、运行时枚举、
  版本 Java 要求）。
- `JavaDownload`：后台 Java 下载的互斥快照（活跃、完成、组件、文件/字节进度、
  结果路径、消息），`fraction()` 供进度条。
- `MftSearch`：MFT 深度搜索的独立状态（与 `JavaDownload` 分开，
  深度扫描不会覆盖常规检测的状态行）；持有一个 `std.atomic.Value(bool)`
  取消标志，同一按钮在扫描中变为"停止扫描"。
- `RemoteInstall`：远程版本安装的状态行（互斥消息缓冲）。安装复用启动的
  `progress` + `running` 通道：`running_install` 标记当前工作线程是安装，
  `pollWorker` 的结束分支据此写日志并 `reloadVersions()` 刷新列表。

## 导航与操作

在“设置 → 外观”切换导航样式和交互音效。对应 [launcher.toml](../core/storage.md) 的 `[settings]`：

```toml
nav_style = "left"
element_sound = false
```

左侧模式按窗口宽度自动切换。宽度至少 1008 DIP 时展开，641 至不足 1008 DIP 显示图标，更窄时隐藏。点击标题栏菜单可以收展；紧凑或隐藏时打开的窗格覆盖内容，点击外部或按 Esc 关闭。顶部模式下用“更多”查看放不下的页面，右侧齿轮进入设置。切换样式保留当前页和返回历史。

按 F6 定位当前导航项，左栏用上下键，顶栏用左右键；Enter 或空格确认，Alt+左方向键返回。Tab / Shift+Tab 切换控件，菜单可用上下键、Home / End 选择，Esc 关闭。页面可用滚轮、Page Up / Page Down、拖动滑块或点击轨道滚动。光标在版本或实例列表内时先滚列表，到边缘后可滚外层页面。

## 绘制与任务

`paintShell` 把业务页映射到 [fluent](fluent.md) 的条目和动作。`paintPageFrame` 使用 `frame.sample` 切页，静态边框内只绘制当前阶段的页面；旧页淡出期间不接受点击。`scrolls` 按页保留滚动位置，窄窗口下设置卡片改排一列，版本、实例的列表放在详情上方。

`tick` 在补间进行时请求重绘，`Present(1, 0)` 跟随屏幕刷新，结束后再绘制一次最终状态。空闲时等待窗口消息；有光标或滚动条延迟时等最近的截止时间，有启动、下载或扫描任务时读取进度。Windows 的“动画效果”开关变动后，在 `WM_SETTINGCHANGE` 中刷新 `motion_mode`。

控件音效由 [feedback](../win/sound.md) 的独立任务播放。文本输入通过 `TextField.insertCodeUnit` 合并 `WM_CHAR` 的 UTF-16 代理对。`caret` 决定输入框滚动位置，`caret_visible` 只控制光标闪烁。
