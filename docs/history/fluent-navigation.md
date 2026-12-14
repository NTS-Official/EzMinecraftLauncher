# Windows 控件库、导航与页面边界（2026-12-14）

## 分层与操作

`build.zig` 导出 Windows 专用模块 `fluent`。标题栏、导航、内容边界、主题、控件、焦点、飞出菜单、滚动与声音均可单独使用。`winui` 保存启动器自己的页面、路由、文案和业务操作，`layout.zig` 安排卡片与列表。旧的 `ui/winui3` 控件已移到 `ui/fluent`，没有并行维护两套实现。参见[接入说明](../ui/fluent.md)与[双页示例](../../src/ui/examples/fluent.zig)。

设置页支持切换左侧自适应导航和顶部导航，以及独立的交互音效。默认左侧，音效关闭。左侧展开与紧凑状态下只描内容区的上边和左边，两边通过左上圆弧相接；隐藏左栏和顶部导航只保留上边。内容与过渡动画裁在内侧，边线不随切页移动。标题栏返回键按页面历史显示。顶栏为当前主项和尾部齿轮留位置，放不下的条目进“更多”。

列表和页面分别记滚动位置，可拖动滑块、点轨道翻页，也可用滚轮和键盘。声音使用系统原始 PCM；首个启用的请求创建后台任务，关闭或退出时取消并等待任务结束。由 WinMM 播放，连续请求会打断前一段，不含 AudioGraph 混音与空间定位。浮层用当前主题颜色和阴影，不采样桌面模糊。

## 微软源码对应位置

- WinUI Gallery：[窗口与标题栏](https://github.com/microsoft/WinUI-Gallery/blob/07ff476140efb9ed8de5e4778160b34d8bbf358f/WinUIGallery/MainWindow.xaml#L24-L62)、[Left 对应 Auto、Top 对应 Top](https://github.com/microsoft/WinUI-Gallery/blob/07ff476140efb9ed8de5e4778160b34d8bbf358f/WinUIGallery/Helpers/NavigationOrientationHelper.cs#L21-L32)、[导航与声音设置](https://github.com/microsoft/WinUI-Gallery/blob/07ff476140efb9ed8de5e4778160b34d8bbf358f/WinUIGallery/Pages/SettingsPage.xaml#L60-L75)。
- WinUI：[641 / 1008 DIP 阈值与 320 DIP 展开宽度](https://github.com/microsoft/microsoft-ui-xaml/blob/60b11bf5e31e55a0403fbfba528b747a60ab41a5/controls/dev/Generated/NavigationView.properties.cpp#L93-L344)、[Minimal 与 TopNavigationMinimal](https://github.com/microsoft/microsoft-ui-xaml/blob/60b11bf5e31e55a0403fbfba528b747a60ab41a5/controls/dev/NavigationView/NavigationView.xaml#L14-L39)、[边线、圆角与指示条尺寸](https://github.com/microsoft/microsoft-ui-xaml/blob/60b11bf5e31e55a0403fbfba528b747a60ab41a5/controls/dev/NavigationView/NavigationView_themeresources.xaml#L208-L266)、[顶部设置项模板](https://github.com/microsoft/microsoft-ui-xaml/blob/60b11bf5e31e55a0403fbfba528b747a60ab41a5/controls/dev/NavigationView/NavigationView_themeresources.xaml#L887-L904)、[指示条动画](https://github.com/microsoft/microsoft-ui-xaml/blob/60b11bf5e31e55a0403fbfba528b747a60ab41a5/controls/dev/NavigationView/NavigationView.cpp#L2423-L2478)。
- [明暗主题颜色](https://github.com/microsoft/microsoft-ui-xaml/blob/60b11bf5e31e55a0403fbfba528b747a60ab41a5/controls/dev/CommonStyles/Common_themeresources_any.xaml)、[标题栏](https://github.com/microsoft/microsoft-ui-xaml/blob/60b11bf5e31e55a0403fbfba528b747a60ab41a5/controls/dev/TitleBar/TitleBar_themeresources.xaml)、[图标提示条件](https://github.com/microsoft/microsoft-ui-xaml/blob/60b11bf5e31e55a0403fbfba528b747a60ab41a5/controls/dev/NavigationView/NavigationViewItem.cpp#L926-L930)、[提示框字号与内边距](https://github.com/microsoft/microsoft-ui-xaml/blob/60b11bf5e31e55a0403fbfba528b747a60ab41a5/controls/dev/CommonStyles/ToolTip_themeresources.xaml#L44-L77)。
- ElementSoundPlayerService：[资源名与格式](https://github.com/microsoft/microsoft-ui-xaml/blob/60b11bf5e31e55a0403fbfba528b747a60ab41a5/dxaml/xcp/dxaml/lib/ElementSoundPlayerService_Partial.h#L206-L224)、[同级取最后一项](https://github.com/microsoft/microsoft-ui-xaml/blob/60b11bf5e31e55a0403fbfba528b747a60ab41a5/dxaml/xcp/dxaml/lib/ElementSoundPlayerService_Partial.cpp#L194-L205)、[优先级](https://github.com/microsoft/microsoft-ui-xaml/blob/60b11bf5e31e55a0403fbfba528b747a60ab41a5/dxaml/xcp/dxaml/lib/ElementSoundPlayerService_Partial.cpp#L454-L481)。

## 构建与验证

Zig 0.17.1。`zig fmt --check build.zig src` 通过。`zig build test` 用新缓存运行 248 项：核心 148、平台 30、控件 52、独立示例 2、启动器界面 16。`zig build test-ui` 包含控件和示例共 54 项。另建一个只导入 `pkg.module("fluent")` 的本地 Zig 项目，验证模块公开入口和两页 WARP 离屏像素读回，3 项通过。

实机在 144 DPI 检查硬件浅色中文和 WARP 深色英文，两种模式都走过五页、返回、缩窄至 400 DIP、浮层开合、37 个本地版本的滚轮翻动、设置页滑块拖动、音效启停、切换样式及重启。英文窄窗通过 F6 和方向键从“更多”切到实例。另用实际鼠标悬停检查顶部齿轮与“更多”提示，保持声音开启时关窗正常。音效测试读到 11 份系统资源，交互和退出未记录播放错误，未做音频回录。离屏测试覆盖矩形与圆角叠加裁剪、文字、图标和透明层；未对原生 WinUI 做逐像素或逐帧等同性验证。

## 空闲内存与动效

本机 i9-14900HX、Intel UHD、165 Hz。ReleaseSmall 默认窗口 1008×680 DIP（1512×1020 客户区像素），左栏展开，音效关闭，独立空游戏与配置目录。每种设备启动三次，均在第 30 秒确认前台可见。`QueryWorkingSet` 中 Shared 位为 0 的驻留页计为私有工作集。MB 为十进制，不主动清理工作集。与[渲染后端的 1500 像素宽测试](d3d11-renderer.md)窗口尺寸不同。

| D3D11 设备 | EXE 字节 | 第 30 秒三次私有 MB | 私有中位 MB | 总工作集中位 MB |
| --- | ---: | --- | ---: | ---: |
| 硬件 | 2,287,616 | 46.83、46.70、46.83 | 46.83 | 81.24 |
| WARP | 2,287,616 | 19.62、18.99、19.56 | 19.56 | 61.17 |

硬件首轮第 10 秒不在前台。其余五轮第 10 和 30 秒均在前台，进程 CPU 时间在两次采样间没有可测增长。低于 30 MB 的是 WARP 的私有工作集。默认仍优先硬件。

硬件计时构建在 `Present(1, 0)` 返回时记录 QPC。左栏测开合、输入焦点和切页，顶栏测切页。每组在前台运行三轮，按动作去掉跨动作的等待，以下为各轮分位数的中位数。数值是应用提交间隔，未测屏幕最终显示延时。

| 导航 | P50 ms | P95 ms | P99 ms |
| --- | ---: | ---: | ---: |
| 左侧 | 6.09 | 12.16 | 12.33 |
| 顶部 | 6.10 | 12.20 | 12.37 |
