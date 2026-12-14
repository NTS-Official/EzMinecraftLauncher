# PROCESS

## 2026-12-14 Windows 可复用控件与导航

已将 `fluent` 作为独立 Zig 模块导出。启动器页面与布局留在 `src/ui/winui3/`，控件库不依赖启动器、配置或翻译。另一个 Zig 项目已通过公开模块运行双页离屏绘制测试。

“设置 → 外观”支持左侧自适应或顶部导航和交互音效。已接入页面边界与裁剪、导航指示条、返回和键盘焦点、窄窗菜单、列表与页面滚动。真实窗口检查了两种主题、中英文和声音启停。248 项测试通过。

ReleaseSmall 前台空主页 30 秒私有工作集中位数：硬件 **46.83 MB**，WARP **19.56 MB**。默认硬件版仍高于 30 MB，低内存构建使用 `-Dd3d11-driver=warp`。

[控件库接入](docs/ui/fluent.md) · [启动器操作](docs/ui/shell.md) · [源码依据与测量](docs/history/fluent-navigation.md) · [D3D11 渲染历史](docs/history/d3d11-renderer.md)
