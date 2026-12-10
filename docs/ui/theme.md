# ui/winui3/theme.zig

运行时主题状态：模式（跟随系统 / 浅色 / 深色）、强调色、Mica 背景的两层渐变。

```zig
var theme = tokens_theme.Theme.init(.{ .mode = .system, .accent = accent_rgb });
defer theme.deinit();
theme.setRequest(.{ .mode = .light, .accent = 0xC50F1F });   // 设置页改动
if (theme.isDark()) { ... }                                  // 绘制分支
const overlay = theme.micaOverlay();                         // 顶层/底层渐变色
```

- `Request{ mode, accent }`：用户在设置页选择的主题与强调色
  （`mode = .system` 表示跟随系统）。
- `Theme.init(request)` / `refresh()`：`refresh` 重新读取系统亮暗与强调色
  （跟随系统模式下每次调用重查）。
- `isDark()`：当前生效的是深色吗。
- `backdropTop()` / `backdropBottom()`：Mica 之上叠加的两层渐变
  （约 86% 不透明度——全强度透传会冲掉文字对比度）。
- `micaOverlay()`：一次性取 `{ top, bottom }` 两个颜色。

`tokens.Rgba` → `d2d.Color` 的转换也在这里（`color` / `colorAlpha`），
绘制代码统一经过这层取色。
