# ui/fluent/tokens.zig

```zig
const ui = @import("fluent");
const accent = ui.tokens.Accent.fromBase(ui.tokens.default_accent);
const palette = ui.tokens.palette(.dark, accent);
const fill = ui.theme.color(palette.card_background);
```

`Rgba.fromHex(0xRRGGBB)` 创建颜色，`Accent` 提供七档强调色。`palette` 按 `.light` 或 `.dark` 生成背景、文字、描边和控件状态色。读取系统配色见 [theme](theme.md)。

`typography` 下的 `caption`、`body`、`body_strong`、`subtitle`、`title` 和 `display` 等值包含字号、行高及字重。`widgets.label` 根据字号选择正文或标题字体，图标用 `widgets.glyph`。

`radii` 指定控件 4、卡片和浮层 8 的圆角；`spacing` 给出间距，`sizes` 给出控件和导航的标准尺寸。尺寸均为 DIP，生成绘制矩形时乘以 DPI 比例。动效见 [anim](anim.md)。
