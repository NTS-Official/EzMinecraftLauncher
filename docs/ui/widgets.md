# ui/fluent/widgets.zig

通过 `const ui = @import("fluent");` 取得 `ui.widgets`。绘制函数接收渲染器、主题、已缩放的矩形和控件状态。状态由宿主持有，布局和命中使用同一份矩形。

## 控件一览

| 函数 | 画什么 | 关键状态 |
| --- | --- | --- |
| `card` | 卡片背景（圆角 + 细描边） | — |
| `divider` | 分隔线 | — |
| `label` | 文本（tokens 排版） | — |
| `button` | 按钮（accent / standard / subtle） | `Interact{hovered, pressed, focused, disabled}` |
| `buttonIcon` | 图标按钮（Segoe Fluent Icons 字形） | 同上 |
| `buttonIconBackground` | 图标按钮的悬停/按下底色（可直接垫在自绘图标后面） | `NavState` |
| `focusRing` | 焦点环（键盘导航） | — |
| `textBox` | 单行输入框 | `TextBoxState`（焦点下划线进度、光标可见性） |
| `navItem` | 导航项（图标 + 文字，折叠态只画图标） | `NavState{selected, placement, icon_spin, ...}` |
| `captionButton` | 自绘标题栏按钮（最小化/最大化/关闭） | hover/pressed |
| `progressBar` | 确定进度条 | fraction ∈ [0,1] |
| `progressRing` | 不确定进度环（旋转） | phase |
| `toggleSwitch` | 开关：滑块位移零时长跳变，尺寸由 `expand` 补间 | `on`、`Interact`、`expand` |
| `checkbox` / `radio` | 复选 / 单选 | `CheckState` |
| `comboBox` / `slider` / `spinButton` | 下拉 / 滑杆 / 步进 | 当前值 |
| `badge` | 徽标 | `BadgeKind{neutral, success, caution, critical, attention}` |
| `infoBar` | 信息条 | `InfoKind{info, success, warning, failure}` |
| `listRow` | 列表行（含 hover） | selected/hover |
| `scrollbar` | 滚动条：`expand` 0..1 驱动 4→12 DIP 展宽并抬升不透明度 | 可见范围、展开量 |
| `elide` / `elideLeft` | 省略号文本（右侧/左侧截断，不拆 UTF-8 码点） | 宽度 |

`toggleSwitch(r, th, rect, on: bool, state: Interact, expand: f32, u: f32)`：
`expand` 由调用侧的 `anim.Tween` 驱动（83ms），0 为常态 12 DIP 滑块，
1 为悬停 14 DIP / 按下 17×14 DIP；`on` 变化本身是零时长跳变，与 WinUI 一致。

`scrollbar(r, th, bar)` 使用 `ui.frame.scrollBar` 返回的几何与透明度，按 `bar.zone` 登记点击。拖动和滚动偏移见 [fluent](fluent.md)。

`labelColumn` 测量一组表单标签，`radioRow` 按文案和可用宽度布置选项，将每项的命中矩形写回调用方。

## 用法约定

- 颜色只从 `theme`/`tokens` 取，不在控件内写死；
- 圆角、间距、字号一律用 `tokens`；
- hover/pressed 状态的透明度过渡由调用侧用 `anim.Tween` 补间后传入；
- 用 `ui.input` 登记命中和遍历焦点，绘制函数不持有业务状态。
