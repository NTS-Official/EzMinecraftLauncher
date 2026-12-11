# ui/winui3/shell.zig

NavigationView 外壳：自绘标题栏 + 可折叠导航窗格 + 五个页面，全部交互状态在这里。

```zig
try mcl.shell.run(allocator, .{ .version = "", .username = "", .root = null });
```

## 页面

`Page` 枚举：`home`、`versions`、`instances`、`settings`、`logs`。
页面历史由 `history`（`ArrayListUnmanaged(Page)`）维护，返回按钮逐级回退。

| 页面 | 内容 |
| --- | --- |
| 主页 | 选实例、填用户名、启动/取消（游戏运行中变"结束游戏"），阶段与进度 |
| 版本 | 列出 `versions\` 下 26.x；启动、校验并修复、开新实例、打开版本目录；底部「远程版本」行可从 Mojang 目录安装最新正式版 |
| 实例 | 左列实例列表，右列编辑名称/内存/Java/资源校验/JVM 参数；复制、设为默认、删除 |
| 设置 | 外观（主题+强调色）、账户、游戏（目录/内存/资源校验）、Java 运行时、日志与诊断 |
| 日志 | 启动与运行日志，可清空、自动滚动；UTC 记录按本地时区显示 |

## 关键状态

- `App`：目录、配置、日志、主题、当前页、语言（`config.language` 的 `.system`
  经平台用户语言在启动时解析）、懒加载缓存（实例列表、日志缓冲、运行时枚举、
  版本 Java 要求）。
- `JavaDownload`：后台 Java 下载的互斥快照（活跃、完成、组件、文件/字节进度、
  结果路径、消息），`fraction()` 供进度条。
- `MftSearch`：MFT 深度搜索的独立状态（与 `JavaDownload` 分开，
  深度扫描不会覆盖常规检测的状态行）；持有一个 `std.atomic.Value(bool)`
  取消标志，同一按钮在扫描中变为"停止扫描"。
- `RemoteInstall`：远程版本安装的状态行（互斥消息缓冲）。安装复用启动的
  `progress` + `running` 通道：`running_install` 标记当前工作线程是安装，
  `pollWorker` 的结束分支据此写日志并 `reloadVersions()` 刷新列表。

## 线程模型

- 主线程：消息泵 + 渲染（`tick` 驱动补间与轮询）。
- 工作线程：`pipeline`（启动/校验）、远程版本安装、Java 下载、MFT 扫描——都
  通过互斥快照与 `app.requestRedraw()` 向主线程单向汇报；关闭窗口时先把
  取消标志置位再 join，避免退出卡在长任务上。

输入：`WM_CHAR` 经 `text_field.insertCodeUnit` 重组 UTF-16 代理对后进
`TextField`（中文可正常输入）；命中测试与键盘焦点在 `App` 内自管。

## 动效状态

动效全部由 `tick()` 采样 `nowMs()` 后按帧绘制，不使用 Composition 动画对象，
因此 D2D 与混合渲染器表现一致。`anyTweenRunning(now)` 决定是否需要继续重绘
（窗口空闲时不空转）。

| 表面 | 状态字段 | 规格 |
| --- | --- | --- |
| 导航选择指示条 | `indicator_anchor/from/to/start_ms/active` | `anim.indicator`（600ms，双条拉伸） |
| 页面切换 | `transition_from/to?`、`transition_active`、`transition_back` | `anim.page`，旧页画在底层并隔断命中 |
| 导航窗格开合 | `nav_expanded`、`nav_tween` | `anim.pane`，CompactInline：标签被裁剪而非淡出 |
| 飞出层 | `flyout_tween` | `anim.popup`（50 DIP 位移 + 淡入淡出） |
| 汉堡键 | `burger_anim`、`burger_start_ms`、`burger_from` | `anim.icon.hamburger`（三根 1 DIP 圆头导轨） |
| 设置齿轮 | `gear_tween` | `anim.icon.gear`（-20° 预备 → 360° 旋转） |
| 键盘焦点下划线 | `focus_tween` | 167ms `fast_out_slow_in` |
| 滚动条展开 | `scroll_expand_tween`、`scroll_hovered/at/left_at`、`scroll_show_until_ms` | `anim.scrollbar`：悬停 400ms 变宽、离开 500ms 收窄、滚动后 2s 收回 |
| 开关滑块尺寸 | `toggle_size_tween` | 83ms，滑块 12→14（悬停）/17×14（按下） |

减少动态效果：`motion_mode`（`anim.Mode`）在启动时取
`system.prefersReducedMotion()`，`WM_SETTINGCHANGE` 时刷新；`motionMs(ms)`
在 `.reduced` 下返回 0，配合 `Track.sample` 的 `.reduced` 分支让所有动效
一帧到位。

页面切换期间 `hit_suppressed` 置位，`pushHit` 直接返回，避免旧页的控件
在新页动画期间被点击。指示条移动时 `beginIndicatorSlide` 从"上一帧的视觉
位置"重新开始，因此连续快速切换不会跳变。
