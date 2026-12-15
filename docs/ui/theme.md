# ui/fluent/theme.zig

```zig
const ui = @import("fluent");
var theme = ui.theme.Theme.init(.system);
theme.setRequest(.light);
const overlay = theme.micaOverlay();
const foreground = ui.theme.color(theme.palette.text_primary);
```

`Request` 可取 `.system`、`.light`、`.dark`。`Theme.init` 读取系统亮暗模式和强调色，`setRequest` 切换选择，`refresh()` 在系统设置变化后重读。`isDark()` 返回实际生效的模式。系统强调色优先取完整七档色阶，缺失时用单色生成色阶，最后回退默认蓝。测试或宿主已有配色时用 `ui.theme.resolve(request, system_mode, accent_shades)`，它不读取系统设置。主题是值，不用释放。

有 DWM Mica 时把 `micaOverlay()` 的 `top` / `bottom` 画到透明背景上；没有系统背景时用 `backdropTop()` / `backdropBottom()` 画不透明渐变。`ui.theme.color` 和 `colorAlpha` 把 [tokens](tokens.md) 的颜色转成 `ui.draw.Color`。
