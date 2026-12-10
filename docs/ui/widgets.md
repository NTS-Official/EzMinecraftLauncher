# ui/winui3/widgets.zig

控件视觉：全部是自由函数，签名模式统一
`(r: *d2d.Renderer, th: *const theme.Theme, rect, scale: f32, state) void`。
数据与行为分离——状态由 `shell.zig` 持有，这里只画。

## 控件一览

| 函数 | 画什么 | 关键状态 |
| --- | --- | --- |
| `card` | 卡片背景（圆角 + 细描边） | — |
| `divider` | 分隔线 | — |
| `label` | 文本（tokens 排版） | — |
| `button` | 按钮（accent / standard / subtle） | `Interact{hover, pressed, disabled}` |
| `buttonIcon` | 图标按钮（Segoe Fluent Icons 字形） | 同上 |
| `buttonIconBackground` | 图标按钮的悬停/按下底色（可直接垫在自绘图标后面） | `NavState` |
| `focusRing` | 焦点环（键盘导航） | — |
| `textBox` | 单行输入框 | `TextBoxState`（焦点、提示文本） |
| `navItem` | 导航项（图标 + 文字，折叠态只画图标） | `NavState{selected, icon_spin, icon_color, ...}` |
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

`scrollbar(r, th, track, first_visible, visible, total, u, expand)`：
`expand` 同时控制宽 4→12 DIP、右移 2→0 DIP、拇指最小长 30→24 与整体不透明度。

## 用法约定

- 颜色只从 `theme`/`tokens` 取，不在控件内写死；
- 圆角、间距、字号一律用 `tokens`；
- hover/pressed 状态的透明度过渡由调用侧用 `anim.Tween` 补间后传入；
- 交互判定（命中测试、键盘焦点）在 `shell.zig`，这里不保存任何状态。
