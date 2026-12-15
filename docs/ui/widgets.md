# ui/fluent/widgets.zig

通过 `const ui = @import("fluent");` 取得 `ui.widgets`。绘制函数接收渲染器、主题、已缩放的矩形和控件状态。状态由宿主持有，布局和命中使用同一份矩形。

## 控件一览

| 函数 | 画什么 | 关键状态 |
| --- | --- | --- |
| `card` | 卡片背景（圆角 + 细描边） | — |
| `divider` | 分隔线 | — |
| `label` | 文本（tokens 排版） | — |
| `button` | 按钮（accent / standard / subtle） | `Interact`，可选图标和悬停、按下进度 |
| `buttonIcon` | 图标按钮（Segoe Fluent Icons 字形） | `NavState` |
| `buttonIconBackground` | 图标按钮的悬停/按下底色（可直接垫在自绘图标后面） | `NavState` |
| `focusRing` | 焦点环（键盘导航） | — |
| `textBox` | 单行输入框 | `TextBoxState`（焦点下划线进度、光标可见性） |
| `navItem` | 导航项（图标 + 文字，折叠态只画图标） | `NavState{selected, placement, icon_spin, ...}` |
| `captionButton` | 自绘标题栏按钮（最小化/最大化/关闭） | hover/pressed |
| `progressBar` | 确定进度条 | fraction ∈ [0,1] |
| `progressRing` | 不确定进度环（旋转） | phase |
| `toggleSwitch` | 开关：滑块位置和尺寸分别传入 | `on`、`Interact`、`expand` |
| `checkbox` / `radio` | 复选 / 单选 | `CheckState` |
| `comboBox` / `slider` / `spinButton` | 下拉 / 滑杆 / 步进 | 当前值 |
| `badge` | 徽标 | `BadgeKind{neutral, success, caution, critical, attention}` |
| `infoBar` | 信息条 | `InfoKind{info, success, warning, failure}` |
| `listRow` | 列表行（含 hover） | selected/hover |
| `scrollbar` | 滚动条：`expand` 0..1 驱动 4→12 DIP 展宽并抬升不透明度 | 可见范围、展开量 |
| `elide` / `elideLeft` | 省略号文本（右侧/左侧截断，不拆 UTF-8 码点） | 宽度 |

`button` 把可选的 `Interact.icon` 和标题并排居中，只留左右内边距。`hover_fraction` 和 `press_fraction` 接收 0～1 的缓动结果，有传值时优先于对应的布尔状态。按下进度把整颗按钮从中心缩到 97.5%，包括文字和图标，命中仍用原矩形。旧调用留空时保留布尔颜色状态和原尺寸。强调按钮标题使用 14 DIP 半粗体，普通和透明按钮标题使用 14 DIP 常规字重。

`toggleSwitch(r, th, rect, on, state, expand, u)`：`state.toggle_fraction` 是滑块的绝对位置（0 关、1 开）；省略时按 `on` 立即定位。`expand` 独立控制滑块从 12 DIP 放大到悬停的 14 DIP 或按下的 17×14 DIP。开关颜色仍由 `on` 和交互状态决定。

`textBox` 的 `focus_p` 让强调线从中心向两侧展开；`text_right` 预留的是物理像素。`comboBox` 使用 `chev_p` 旋转箭头，选项列表用 `flyout.arrange`、`paintSurface`、`paintOption` 分开绘制。`infoBar` 用严重度图标和同色浅底区分消息，正文保持主题的正文色。

`scrollbar(r, th, bar)` 使用 `ui.frame.scrollBar` 返回的几何与透明度，按 `bar.zone` 登记点击。拖动和滚动偏移见 [fluent](fluent.md)。

`labelColumn` 测量一组表单标签，`radioRow` 按文案和可用宽度布置选项，将每项的命中矩形写回调用方。

启动器把这些控件组合成 [页面组件](winui3.md)。`components.card` 预留右侧控件区，传入 `option` 后显示可聚焦的悬停复制入口；`expander` 用于折叠启动默认值。`selectorBar` 和 `infoBar` 复用同一份命中列表。模态输入和跨实例多选使用 `dialogs.paint`。

## 用法约定

- 颜色只从 `theme`/`tokens` 取，不在控件内写死；
- 圆角、间距、字号一律用 `tokens`；
- 动画进度和状态由调用侧维护，控件只读取当前帧的值；
- 用 `ui.input` 登记命中和遍历焦点，绘制函数不持有业务状态。
