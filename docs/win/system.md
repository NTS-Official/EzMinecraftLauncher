# platform/win/system.zig

系统状态读取与窗口修饰：亮暗、强调色、Mica、圆角、语言、打开目录。
全部 best-effort：能力不足时返回默认值，不报错。

```zig
const dark = system.isDarkMode();
const accent = system.accentRgb();              // ?u32，注册表读取
const lang = system.userLanguage();             // .zh_cn / .en_us
const reduced = system.prefersReducedMotion();
_ = system.applyBackdrop(hwnd, .mica);          // 返回是否成功
```

| API | 作用 |
| --- | --- |
| `isDarkMode()` | 系统应用主题是否深色（注册表 `AppsUseLightTheme`） |
| `accentRgb()` | 系统强调色（ARGB）；`accentRamp()` 取 7 档色阶（缺档时由基色推导） |
| `setDarkTitleBar(hwnd, dark)` | 深色标题栏属性（`DWMWA_USE_IMMERSIVE_DARK_MODE`） |
| `setCorners(hwnd, CornerPreference)` | 窗口圆角（`DWMWA_WINDOW_CORNER_PREFERENCE`：default/square/round/round_small） |
| `applyBackdrop(hwnd, Backdrop)` | 设置系统后台类型（Mica / Mica Alt / Acrylic）；Windows 10 或 `DwmSetWindowAttribute` 失败时返回 false，调用侧回退不透明渐变 |
| `setBorderColor(hwnd, color)` | 窗口描边色（`DWMWA_BORDER_COLOR`） |
| `frameExtent(dpi)` | 无边框窗口的实际边框厚度（DPI 换算） |
| `prefersReducedMotion()` | 系统减少动态效果设置 |
| `UserLang` / `userLanguage()` | 用户默认 UI 语言归类为 `.zh_cn` / `.en_us`（`GetUserDefaultUILanguage`） |
| `openPath(path)` | `ShellExecuteW` 打开目录/文件（best-effort） |

窗口修饰的组合用法：`applyBackdrop` 开 Mica → `setDarkTitleBar` 跟随主题 →
`setCorners(.round)` → `setBorderColor` 跟随强调色。
## DPI 感知

```zig
system.setProcessDpiAwareness(aware: bool) void
```

`true` 应用 `PER_MONITOR_AWARE_V2` 上下文，`false` 应用 `UNAWARE`。必须在
进程第一个窗口/HDC 之前调用且只调用一次（上下文不可二次设置）；失败时
`true` 路径回退到 shcore `SetProcessDpiAwareness`（Windows 8.1–10 1507），
`false` 路径本就是进程默认状态，无需回退。DPI_AWARENESS_CONTEXT 是负数
常量的伪句柄，winuser 头里以宏定义，`system.zig` 手工构造。