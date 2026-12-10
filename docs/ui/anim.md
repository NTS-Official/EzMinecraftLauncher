# ui/winui3/anim.zig

Fluent 动效：XAML 主题字典数值的 Zig 版本。

## 时长

| 常量 | 毫秒 | 用途 |
| --- | --- | --- |
| `normal_ms` | 250 | 展开/收起、页面过渡 |
| `fast_ms` | 167 | 控件高亮、按钮反馈 |
| `faster_ms` | 83 | 悬停微动 |

## 缓动曲线

- `Curve.fast_out_slow_in`：cubic-bezier(0, 0, 0, 1)——入场默认；
- `Curve.slow_out_fast_in`：cubic-bezier(1, 0, 1, 1)——退场；
- `Curve.linear`：进度条等连续量；
- `Curve.at(x)`：任意 t ∈ [0,1] 求值。

## Tween

```zig
var tw = anim.Tween{};
tw.begin(now_ms, 0.0, 1.0, anim.fast_ms, .fast_out_slow_in);
...
const v = tw.value(now_ms);          // 0..1，结束后停在终点
if (tw.settled(now_ms)) tw = .{};    // 到位即重置
```

- `Tween.begin(now_ms, from, to, duration_ms, curve)`：开始补间。
- `value(now_ms)`：按曲线插值；`settled(now_ms)`：是否已到终点。
- 系统开启"减少动态效果"时（`system.prefersReducedMotion()`），调用侧把时长归零。

纯计算模块，无 I/O，可直接单测。
