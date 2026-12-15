# ui/fluent/tokens.zig

```zig
const ui = @import("fluent");
const accent = ui.tokens.Accent.fromBase(ui.tokens.default_accent);
const palette = ui.tokens.palette(.dark, accent);
const fill = ui.theme.color(palette.card_background);
```

`Rgba.fromHex(0xRRGGBB)` 创建颜色，`Accent` 提供七档强调色。`palette` 按 `.light` 或 `.dark` 生成背景、文字、描边和控件状态色。卡片保留透底，聚焦输入框和菜单用各自的不透明底色。强调填充使用深色主题的 Light2、浅色主题的 Dark1，填充上的文字分别用深色、浅色。读取系统配色见 [theme](theme.md)。

`typography` 下的 `caption`、`body`、`body_strong`、`subtitle`、`title` 和 `display` 等值包含字号、行高及字重。`widgets.label` 为 12 DIP 辅助文字、14 DIP 正文、28 DIP 半粗标题分别选用 Segoe UI Variable Small、Text、Display。14 DIP 分组标题用 `body_strong`。图标用 `widgets.glyph`。

`radii` 指定控件 4、卡片和浮层 8 的圆角；`spacing` 给出间距，`sizes` 给出控件和导航的标准尺寸。尺寸均为 DIP，生成绘制矩形时乘以 DPI 比例。动效见 [anim](anim.md)。

左侧导航默认展开 200 DIP、折叠 48 DIP，行高 36 DIP，选择条 3×16 DIP。连续放在末尾的 `.footer` 按原顺序贴底，`layout.footer_note` 在有空间的展开侧栏仍可用。用 `Item.separator_before = true` 给对应左栏条目前留出分隔线；顶部模式忽略这个字段，尾部条目仍作为图标操作。`physicalPixel(dpi)` 返回一个物理像素所占的 DIP（`96 / dpi`）。D3D11 已使用物理坐标，内描边传外侧矩形和宽度 1，渲染器将四边对齐整数像素后向内覆盖，中心线距边界半个像素。
