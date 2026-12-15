# ui/fluent/anim.zig

Fluent 动效内核：XAML 主题字典与 WinUI 控件源码中的数值在这里以纯函数/纯数据
形式重放。模块无 I/O、无全局状态，可直接单测。

## 时长与曲线

| 常量 | 毫秒 | 来源 |
| --- | --- | --- |
| `anim.normal_ms` | 250 | `ControlNormalAnimationDuration` |
| `anim.fast_ms` | 167 | `ControlFastAnimationDuration` |
| `anim.faster_ms` | 83 | `ControlFasterAnimationDuration` |

`anim.curve` 命名空间里的缓存曲线：

| 名称 | cubic-bezier | 用途 |
| --- | --- | --- |
| `linear` | (0,0,1,1) | 进度、指示条位置 |
| `fast_out_slow_in` | (0,0,0,1) | 默认入场（控件高亮、展开） |
| `split_view_pane` | (0, 0.35, 0.15, 1) | SplitView 窗格开合 |
| `entrance_page` | (0.1, 0.9, 0.2, 1) | 页面进入位移 |
| `exit_page` | (0.7, 0, 1, 0.5) | 页面退出淡出 |
| `indicator_grow` | (0.9, 0.1, 1, 0.2) | 指示条拉伸 |
| `indicator_shrink` | (0.1, 0.9, 0.2, 1) | 指示条收缩 |
| `hamburger_press` / `hamburger_release_a` / `hamburger_release_b` | (0.167,0.167,0,1) / (0.85,0,0.75,1) / (0.35,0,0,1) | 汉堡键按下/回弹 |
| `gear_press` / `gear_spin` | (0.167,0.167,1,1) / (0,0,0,1) | 设置齿轮预备/旋转 |
| `progress_ring` / `progress_bar` | (0.167,0.167,0.833,0.833) / (0.4,0,0.6,1) | 不确定进度环/条 |

`curve.at(x)` 用二分法求 t；`Curve` 是值类型，可放进 `const`。

## 三种插值入口

```zig
// 单段补间：任意 from→to
const anim = @import("fluent").anim;
const v = anim.curved(from, to, elapsed_ms, duration_ms, anim.curve.fast_out_slow_in);

// 阶跃：只跳到终点（WinUI 的 DiscreteObjectKeyFrame）
const p = anim.stepped(0.5);

// 关键帧轨道：时间轴上多段，可混合线性/贝塞尔/阶跃
const track = anim.Track{
    .duration_ms = 600,
    .keys = &.{
        .{ .at = 0.0, .value = 0.0, .ease = .linear },
        .{ .at = 1.0 / 3.0, .value = 1.0, .ease = .step },
        .{ .at = 1.0, .value = 1.0, .ease = .{ .bezier = anim.curve.indicator_grow } },
    },
};
const x = track.sample(elapsed_ms, .full); // t 按 delay_ms 平移后夹紧
const y = track.endValue();
if (track.running(elapsed_ms)) { ... }
```

`anim.Mode` 取 `.full` 或 `.reduced`；`.reduced` 时保留轨道延迟，延迟过后跳到终值。

## 具名动效规格

`anim.indicator`（NavigationView 选择指示条）

| 字段 | 值 | 说明 |
| --- | --- | --- |
| `duration_ms` | 600 | 整段动画 |
| `pivot` | 1/3 | 位置阶跃发生点（必须在 1/3 处断成关键帧，不能写 0.333） |
| `switch_ms` | 200 | 位置/缩放基准点切换，等价 WinUI 的 centerPoint 动画 |
| `width` / `height` / `radius` | 3 / 16 / 2 DIP | 侧栏竖直指示条 |

`indicator.bar(from_px, to_px, outgoing, elapsed_ms)` 返回一帧
`Bar{ top, height, alpha }`：同一套参数分别算“旧的离场条”和“新的入场条”，
调用侧叠画两个圆角矩形即可。位移过程 = 先拉伸、再收缩，位置在 200ms 处阶跃。
拉伸方向跟随目标：向下移动时顶边钉在旧行、底边先伸到新行底部；向上移动时
底边钉在旧行底部、顶边先伸到新行顶部（等价 WinUI 把 `CenterPoint.Y` 取
`0` 或 `dimension`），因此上下切换的拉伸手感一致。

`navigation.indicator` 根据当前矩形计算端点，`navigation.paint` 把左栏的 Y 或顶部栏的 X 换算成 DIP 输入 `bar`，返回值沿相应轴绘制。标题栏或 DPI 改变后重新布局即可。

`anim.page`（Frame 页面切换）

- `duration_ms = 450`；`forward_in` / `forward_out` / `back_in` / `back_out`
  各是一条 `Transition{ opacity, translate }`（`Track`）。
- 前进：旧页 150ms 淡出；新页在 150ms 时出现，接着在 300ms 内从下方 140 DIP 移入。
- 返回：旧页立即下落 0→140 DIP 并淡出；新页前 150ms 不透明度为 0，之后 300ms 淡入。

`anim.pane`：SplitView 窗格，打开 `open.duration_ms = 200`，关闭 `close.duration_ms = 100`，
共用 `split_view_pane` 曲线。

`anim.popup` 的位移为 14 DIP，`open_track` 和 `close_track` 均为 167ms。启动器的下拉菜单和页内标签使用 167ms 减速位移，透明度在前 83ms 升满。开关滑块和按钮松开回弹用 167ms，悬停与按下用 83ms。

`ContentDialog` 打开时用 250ms 从 1.05 倍缩至原尺寸，遮罩随面板淡入。关闭时保持原尺寸，用 167ms 淡出；淡出结束前拦截背景输入。

`anim.scrollbar`：折叠宽 8、展开宽 12 DIP，拇指最小 30，展开延迟 400ms、
收起延迟 500ms、静止 2000ms 后收回（收缩动画 2100ms 起跑），
`expandWidth/ collapseWidth/ expandOffset` 及两条不透明度轨道。

`anim.button.scale(press_fraction)`：接收 0～1 的按下进度，返回 1～0.975 的缩放。给 `widgets.button` 传 `Interact.hover_fraction` 和 `press_fraction` 即可驱动颜色与缩放，开始、反转、结束和减少动态效果均由宿主决定。

`anim.toggle`：轨道 40×20 DIP，滑块常态 12、悬停 14、按下 17×14 DIP。通过 `Interact.toggle_fraction` 独立驱动滑块位置，省略时直接跳到 `on` 对应的一端。`TextBoxState.focus_p` 用 0～1 表示焦点线从中心展开的程度。

`anim.progress_ring.frame(elapsed_ms)` 返回 `{ rotation_deg, trim_start, trim_end }`
（2000ms 周期）；`anim.progress_bar.indicators(elapsed_ms)` 返回两条不确定进度条的
位移比例 `[2]f32`。宿主当前只画确定进度，这两组规格供将来使用。

`anim.icon.hamburger`：导轨长 15 DIP，按下压缩到 7.82，回弹越过 15.72；
`pressLength(elapsed)`（150ms）、`releaseLength(pressed_from, elapsed)`（317ms）。

`anim.icon.gear.State` 记录 `.idle`、`.pressed` 或 `.spinning`；后两项携带起始时间。按下转到 -20°（150ms），触发后转到 360°（650ms）。`fraction` 返回旋转圈数，`running` 表明是否还需要动画帧。

## 减少动态效果

`anim.Mode` 由宿主根据 `system.prefersReducedMotion()` 选定，并在 `WM_SETTINGCHANGE` 时刷新。`frame.sample` 在 `.reduced` 下直接返回稳定页面，`navigation.arrange` 将展开进度置为目标值并清除移动中的指示条。需要立即到位的数值用 `Tween.set`。
