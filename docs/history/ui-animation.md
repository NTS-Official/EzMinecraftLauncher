# UI 动效：WinUI 源码级复刻

2026-12-10 完成。目标：让外壳的转场、指示条、控件反馈与 WinUI 3（microsoft-ui-xaml）
模板数值一致，并且在 D2D 与混合（CPU 像素）两个渲染后端上表现相同。

## 渲染器原语

- `d2d.zig` / `hybrid_painter.zig` 增加 `Point`、`pushOpacity`/`popOpacity`
  （D2D 用 `ID2D1Layer`，混合用预乘表面快照回混）、`fillContours`
  （偶奇扫描线填充，可挖洞）。
- 这是页面淡出、飞出层淡入与齿轮图形共用的基础。

## 动效内核 `anim.zig`

- `Curve` 改为高精度二分（32 次迭代，误差 < 1e-6）；新增
  `Ease{linear, bezier, step}`、`Keyframe`、`Track`（可减速模式采样）、
  `curved`、`stepped` 与全部用到的 cubic-bezier 常量。
- 具名规格：`indicator`（600ms 双条拉伸，位置在 1/3 处阶跃）、
  `page`（前进/返回四条轨道，450ms）、`pane`（开 200/关 100ms）、
  `popup`（50 DIP 位移）、`scrollbar`（400/500/2000ms 展开与收回）、
  `toggle`（零时长位移 + 83ms 尺寸）、`progress_ring`、`progress_bar`、
  `icon.hamburger`（150/317ms 三导轨）、`icon.gear`（-20° 预备 + 650ms 旋转）。

## 外壳 `shell.zig`

- 导航指示条从单矩形补间改为两条（离场 + 入场）同时绘制，连续切换从上一帧
  视觉位置重启，不再跳变。
- 页面切换：旧页作为底层、带位移与透明度淡出，并置 `hit_suppressed` 隔断命中；
  新页按 WinUI EntranceNavigationTransitionInfo 组合透明度阶跃与 140 DIP 位移。
- 导航窗格按 CompactInline 处理：开合 200/100ms，标签由裁剪决定可见性，
  不再单独淡入淡出。
- 汉堡键改为三根 1 DIP 圆头导轨，按压缩短、松开回弹；齿轮按
  -20°→360° 旋转，时长取自规格。
- 滚动条悬停 400ms 展宽、离开 500ms 收窄、滚动后 2s 自动收回；
  开关滑块尺寸 83ms 补间。

## 减少动态效果

- `system.prefersReducedMotion()`（`SPI_GETCLIENTAREAANIMATION`）映射到
  `anim.Mode`，`WM_SETTINGCHANGE` 时刷新；`motionMs` 把时长归零，
  `Track.sample` 在 `.reduced` 下直接返回终点，动效一帧到位。

## 修正：DPI 感知与指示条单位

- exe 缺失 RT_MANIFEST 的根因是 Debug 构建走自托管后端，该路径不处理
  `addWin32ResourceFile`；恢复 LLVM 后端后资源随 exe 输出，窗口 DPI 从
  96 变为 144，界面不再被位图拉伸。
- manifest 的 `assemblyIdentity/@version` 补成四段，否则进程在 SxS 阶段
  报并行配置错误并退出。
- 指示条此前把行中心像素直接当成条顶边传入 `indicator.bar`，飞行过程中
  整体低 8 DIP；改为“DIP 中心 + 半高偏移”后与行中心严格对齐，静止与飞行
  两段位置连续。
- 齿轮由单条连续补间改为按下/旋转两段状态机，松开触发页面切换时一次性
  转满 360°，符合 AnimatedSettingsVisualSource 的状态切换语义。

## 验证

- `zig fmt --check`、`zig build`、`zig build test`、`zig build -Dhybrid=true` 均通过。
- 视觉核对：由仓库维护者运行后确认。
