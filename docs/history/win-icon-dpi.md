# win：应用图标与 DPI 感知设置

## 应用图标（2026-12-11）

应用图标来自 `resources/icon.png`，经 `pwsh tools/make-icon.ps1` 生成
`src/platform/win/app.ico`：ffmpeg（lanczos）缩放为
16/24/32/48/64/128/256 七档 32bpp BGRA 帧，脚本打包 ICO 容器
（BITMAPINFOHEADER 的 `biHeight` 按图标格式加倍、XOR 行底行优先、AND 掩码
全零由 alpha 通道承担）。全尺寸 BMP 帧：`LoadImage` 在部分系统组件上只对
256×256 接受 PNG 压缩帧，小尺寸 PNG 帧会加载失败。

## 圆角处理（2026-12-11）

包进应用的全部图标产物统一做 WinUI 风格圆角（半径 = 边长 × 0.225，
`-RadiusRatio` 可调）：

- `tools/make-icon.ps1` 在 ffmpeg 缩放后对每档帧做抗锯齿圆角蒙版
  （System.Drawing：LockBits 装载原始 BGRA → `GraphicsPath` 四角
  `AddArc` 拼圆角矩形 → `SetClip` + `SmoothingMode.AntiAlias` 重绘到
  透明画布）。
- ICO 的 32bpp XOR 行按 GDI 约定按预乘 alpha 解释，脚本把圆角边缘的
  直通 alpha 帧预乘后再打包（`(c*a+127)/255`），避免边缘亮边。
- 产物二：`src/ui/winui3/assets/app_logo_64.bgra`——标题栏 logo 块
  （`shell.zig` `@embedFile`），64×64 直通 alpha，`drawImageRound`
  的圆角裁剪此时只是保险。
- 验证：ICO 64 帧（`Icon.ToBitmap`）与从编译产物 exe `ExtractIcon`
  提取的 48px 图标均为圆角渲染。

接线：

- `resource.rc`：`AppIcon ICON "app.ico"`（RT_GROUP_ICON，字符串名）。
- `host.Window` 注册窗口类时按字符串名 `LoadIconW`（大图标）与
  `LoadImageW`（`SM_CXSMICON`/`SM_CYSMICON` 小图标）填 `hIcon`/`hIconSm`。
- 任务栏、Alt+Tab、exe 文件图标（Explorer）三者同源。
- 图标随 exe 重新编译自动更新：修改 `icon.png` 后重跑脚本即可。

两个资源格式细节：数字资源 id 经 MAKEINTRESOURCE 整数指针传入
`LoadIconW`，奇数 id 不满足 Zig `[*c]const c_ushort` 对齐，故资源名采用
字符串；`LoadImageW` 返回的 HANDLE 转回 `HICON` 时句柄值常为奇数，对齐
断言在 Debug 构建会 panic，转换处局部关闭运行时安全检查。

## settings.dpi_awareness（2026-12-11）

`launcher.toml` 的 `[settings] dpi_awareness`（默认 `true`）控制进程 DPI
感知，重启生效：

- `true`：`SetProcessDpiAwarenessContext(PER_MONITOR_AWARE_V2)`，DPI 变化
  实时重排（`WM_DPICHANGED`）。
- `false`：`UNAWARE`，DWM 对整个窗口位图拉伸（96 DPI 逻辑像素渲染）。

manifest 不声明任何 DPI 感知——感知上下文每进程只能设置一次，manifest 先
声明再运行时调用会被 `ERROR_ACCESS_DENIED` 拒绝。进程以不感知启动，UI 启动
时 `shell.initApp` 读到该设置后立刻调
`system.setProcessDpiAwareness`（`platform/win/system.zig`），早于首窗口与
任何 HDC 创建。`true` 在无 `SetProcessDpiAwarenessContext` 的老系统回退
shcore `SetProcessDpiAwareness(PROCESS_PER_MONITOR_DPI_AWARE)`。

配置兼容：`launcher.schema.toml` 中该元素在 `[elements.settings]` 下
（`type = "boolean"`）。
