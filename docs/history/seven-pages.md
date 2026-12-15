# Windows 七页界面（2026-12-14 至 2026-12-15）

## 页面和交互

启动、管理、下载、账户、调试、关于、设置使用同一个窗口。左栏保留五个主要入口，关于和设置贴底。启动页使用实例与账户选择框，启动任务使用固定的实例名、版本、内存和 Java 摘要。阶段节点跟随核心事件，批次进度在同一阶段内平滑推进。管理和下载采用页内标签，设置与调试使用单列卡片。

数据仍保存在原来的 `launcher.toml` 和 `instance.json`。单项复制支持实例名称、运行内存、Java 路径、资源校验和 JVM 参数。账户和实例操作、待接入功能见[操作说明](../ui/shell.md)。

## 文件清单

| 目录与变动 | 文件 | 职责 |
| --- | --- | --- |
| `src/ui/winui3/` 修改 | `root.zig`、`shell.zig`、`layout.zig`、`l10n.zig` | 入口、窗口与路由、列宽与可见行、中英文文案 |
| `src/ui/winui3/` 新增 | `model.zig`、`bindings.zig`、`profiles.zig`、`clipboard.zig` | 窗口状态、核心接口调用、配置编辑、Unicode 剪贴板 |
| `src/ui/winui3/` 新增 | `components.zig`、`dialogs.zig`、`overlays.zig` | `SettingsCard`、`SettingsExpander`、`SelectorBar`、`InfoBar`、`ContentDialog`、`CopyBroadcastDialog` 和菜单的布局、绘制与动作 |
| `src/ui/winui3/` 新增 | `pages.zig`、`stage.zig`、`library.zig`、`catalog.zig`、`debug_page.zig`、`surface_test.zig` | 页面与舞台、版本和账户列表、远程目录、调试工具和 WARP 窗口内容测试 |
| `src/ui/fluent/` 修改 | `tokens.zig`、`theme.zig`、`widgets.zig`、`anim.zig`、`flyout.zig`、`frame.zig`、`navigation.zig`、`text_field.zig`、`title_bar.zig` | 深浅色、物理像素、图标与字重、控件动效、多个底部入口、输入和返回键 |
| `src/platform/win/` 修改 | `font_set.zig`、`paint_types.zig`、`renderer.zig`、`renderer_test.zig`、`ui.hlsl` | 小字号字体、逐图元透明度、椭圆光晕与像素测试 |
| 构建和资源修改 | `build.zig`、`resources/i18n/zh_cn.json`、`resources/i18n/en_us.json`、`resources/schemas/i18n.schema.json` | 包版本号、中英文翻译及键校验 |

## 绘制与验证

Win32 窗口沿用 D3D11、DirectComposition、DirectWrite 灰度字形和 DWM Mica。界面通过 `pushAlpha` / `popAlpha` 调整图元透明度，光晕在几何像素着色器里计算边缘衰减。圆角、裁剪、切页和弹窗不额外分配离屏纹理。静止时使用 `GetMessageW`；动画帧由 `Present(1, 0)` 同步。

Zig 0.17.1，Windows 默认 Debug 构建。`zig build --summary all` 通过 12/12 步，`zig build test --summary all` 通过 20/20 步。使用新缓存 `zig build test --cache-dir .zig-cache/seven-final -j4 --summary all` 重跑，297 项全部通过：核心 148、Windows 平台 34、Fluent 62、独立示例 2、启动器界面 51。构建与测试无警告或泄漏报告。`zig fmt --check build.zig src` 和 `git diff --check` 通过。中英文资源与 JSON Schema 的 318 个键一致。

WARP 覆盖 100%、125%、150% 缩放，中英文、深浅主题、空列表、已配置实例、七页及管理和下载标签、400 × 360 DIP 和 4K 最大化布局。检查了控件命中区、重叠、裁剪和启动按钮像素。远程版本目录使用本地 HTTP 服务；账户和实例写入使用临时目录。

实机为 D3D11 硬件设备，144 DPI。便携版窗口正常尺寸 1512 × 1020，最小 600 × 540，最大化 2560 × 1368，最小化后还原到最大化并正常关闭。未连接正式下载服务、启动真实游戏、执行全盘 MFT 扫描或覆盖系统剪贴板。未测量发布版内存和帧率。
