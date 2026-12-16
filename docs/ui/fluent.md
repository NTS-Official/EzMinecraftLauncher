# fluent：Windows 控件库

在 `build.zig` 中给页面模块添加 `page_module.addImport("fluent", fluent);`，在 Zig 里统一用 `const ui = @import("fluent");`。`fluent` 是 `b.addModule` 公开的模块，直接依赖 `win32`，使用 D3D11 和 DirectWrite。应用提供窗口、渲染目标、输入、时间、翻译和页面数据。没有现成窗口时可从 `ui.host` 创建 [Window 和 Composition](../win/host.md)，把合成表面传给 `ui.draw.init`。库不导入 `emcl`、`winui`、配置表或启动器资源。

在另一个 Zig 项目使用时，把本包作为依赖加入 `build.zig.zon`（下例以 `ez` 为依赖名）。在对方的 `build.zig` 里把公开模块加给自己的页面模块：

```zig
const pkg = b.dependency("ez", .{ .target = target, .optimize = optimize });
page_module.addImport("fluent", pkg.module("fluent"));
```

[双页示例](../../src/ui/examples/fluent.zig) 只导入 `std` 和 `fluent`。`zig build test-ui` 可单独运行控件测试和示例：WARP 离屏绘制两种不同的页面布局，读回并比较内容区像素，不弹窗口。

## 列表布局

`ui.list.layout(width, scale)` 返回工具栏换行、首行位置和行距。`ui.list.extent(grid, count)` 计算滚动高度，`ui.list.actions(n, area, gap)` 将操作区均分为 n 个按钮区域。

## 组装页面

每个窗口保存一份 `ui.navigation.State` 和按显示顺序排列的 `[]ui.navigation.Item`，每个条目提供 UTF-8 的 `label` 和可选图标。末尾可连续放置 `.role = .footer` 条目，左栏按顺序贴底，顶部模式下靠右显示图标。`separator_before` 在左栏分隔相邻组。页面标识与条目下标的对应关系由应用决定。不要跨帧引用临时文本。

以下片段放在 `ui.draw.begin` 和 `ui.draw.end` 之间。`bounds` 是扣除标题栏的客户区，单位为物理像素，`scale = DPI / 96`。`now_ms` 使用同一单调时钟。

```zig
const ui = @import("fluent");
const nav = ui.navigation;

pub fn paint(r: *ui.draw.Renderer, th: *const ui.theme.Theme, state: *nav.State, items: []nav.Item, view: nav.View) void {
    if (view.style == .top) nav.measure(r, items, view.scale);
    const layout = nav.arrange(state, view, items);
    {
        ui.frame.begin(r, th, layout.surface);
        defer ui.frame.end(r);
        const page = layout.surface.inner.rect.inset(24 * view.scale);
        ui.widgets.card(r, th, page, view.scale, false);
    }
    nav.paint(r, th, state, .{ .layout = layout, .items = items, .now_ms = view.now_ms });
}
```

把 `card` 换成任意页面树即可。`frame.begin/end` 画固定背景和内描边，并把页面裁在边线以内；切页时按 `frame.sample` 移动内容，并用 `draw.pushAlpha` / `draw.popAlpha` 控制逐图元透明度，只有新页面登记输入。导航在内容之后画，让收窄时打开的窗格盖在页面上。

标题栏可独立使用 `ui.title_bar.paint`，返回的 `targets[0..count]` 只包含可见按钮的矩形。宿主设置 `back = app.history.items.len != 0`，没有历史记录时返回键不占位，也不接收点击。`maximized = true` 时隐藏顶边并显示还原图标，普通窗口按主题的分隔线颜色绘制 1 个物理像素的顶边。

## 布局与输入

`nav.View.style` 支持 `.left` 和 `.top`。左侧按 `dimensions` 中的宽度阈值自动展开、收成图标或隐藏；调用 `nav.toggle` 开合。顶部导航在标签、字号或 DPI 变化时重新 `measure`，其他帧可复用测量结果。`arrange` 每帧写回 `item.rect`；只登记非空矩形。`layout.more` 存在时，用 `overflow_count` 和 `nav.overflowIndex` 把菜单行映射回原条目。

用 `ui.input.Target(Action)` 按绘制顺序登记应用自定义动作，`hitTest` 从上层往下命中，`traverse` 按 Tab 或组内方向键遍历。`ui.flyout.arrange` 用锚点、可见空间和焦点行安排菜单；图标悬停时把 `nav.hint` 返回的提示交给 `ui.flyout.paintTip`。

`ui.frame.scroll` 用 DIP，`rows` 用行号，两者都返回 `Scroll`。用 `scrollBar` 的同一份 `Bar` 绘制和处理点击。`pressBar` 给出翻页位置或拖动起点，捕获指针后用 `dragOffset` 算新位置，松开或失去捕获时结束。`advanceRail` 和 `railDeadline` 控制展开及收回；没有动效或截止时间时可等待输入。

[主题](theme.md) · [颜色与尺寸](tokens.md) · [控件](widgets.md) · [动画](anim.md) · [文本输入](text_field.md) · [音效与关闭流程](../win/sound.md) · [绘制后端](../win/renderer.md)
