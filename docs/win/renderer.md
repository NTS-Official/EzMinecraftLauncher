# Windows 绘制

```powershell
zig build -Doptimize=ReleaseSmall
zig build -Doptimize=ReleaseSmall -Dd3d11-driver=warp --prefix zig-out/warp
```

默认 `-Dd3d11-driver=auto`，优先硬件设备。`warp` 使用 Windows 的 D3D11 软件设备，
着色器、排版和合成方式相同。它在部分显卡驱动上能减少私有工作集，动效期间会增加 CPU 计算量。
两条命令的程序分别在 `zig-out/bin/`、`zig-out/warp/bin/`。启动日志的 `D3D11 hardware`
或 `D3D11 warp` 标识实际设备。驱动选择只在构建时设置。

## 在 UI 线程绘制

页面从 `@import("fluent").draw` 取得绘图入口，平台模块可直接使用 `@import("win32").renderer`。坐标、线宽、字号均用物理像素，
布局层按 `windowDpi(hwnd) / 96` 缩放一次。颜色为直通 RGBA 浮点值，着色器输出预乘颜色。

```zig
const draw = @import("win32").renderer;
var r = try draw.init(&comp);
defer draw.deinit(&r);

try draw.begin(&r, draw.Color.hex(0).withAlpha(0));
const card = draw.Rect{ .x = 20, .y = 20, .w = 240, .h = 64 };
draw.fillRound(&r, card, 8, draw.Color.hex(0x202020));
draw.text(&r, "主页", card.inset(12), .{ .size = 18 });
try draw.end(&r);
try comp.present();
```

`r` 借用 `comp` 的设备和立即上下文，跨帧复用。`begin` 到 `end` 之间按调用顺序合并相邻的同类绘制，
纹理变化时分批。绘制出错时由 `end` 统一返回该帧的首个错误，调用方跳过提交。
调整大小和设备恢复见 [host](host.md)。

- `pushClip` 压入矩形裁剪；`pushClipTopLeft` 只圆左上角，两者都用 `popClip` 恢复。
  裁剪使用窗口客户区坐标，适用于纯色、文字和图标；旋转只影响绘制内容。最多同时压入 15 层，可混合矩形和圆角。
  `intersection(a, b)` 返回矩形交集，可用于命中区域；它不计算圆角内外。
- 先压入裁剪再 `pushOpacity`，画完后依次 `popOpacity`、`popClip`。透明层内部压入的裁剪要在 `popOpacity` 前弹出。
  透明层只有一层，进入透明层前的裁剪在合成时应用一次；层内新增的裁剪只影响层内绘制。
  同一目标上的重叠圆弧按较小的像素覆盖率求交，重复圆弧只算一次；跨透明层的不同裁剪若在同一像素处交叉，
  抗锯齿覆盖率会分两次相乘。裁剪本身不创建纹理，圆弧集合变化时分批；只有透明层使用临时纹理。
- `rotateAround` 的角度单位为度，绘制完调用 `resetTransform`。
- `drawLogo` 输入固定的 64×64 直通 BGRA 图标，首次绘制上传。窗口与任务栏图标见 [平台资源](platform.md)。

面板可用同一个矩形和外半径来填充、裁剪内容、画内描边。半径限制在 `0` 到短边的一半，
描边宽度支持小数，只沿上边、左上圆弧和左边向内绘制。

```zig
draw.fillRoundTopLeft(&r, card, 8, draw.Color.hex(0x202020));
draw.pushClipTopLeft(&r, card, 8);
draw.text(&r, "主页", card.inset(12), .{ .size = 18 });
draw.popClip(&r);
draw.strokeTopLeft(&r, card, 8, draw.Color.hex(0x404040), 1);
```

## 字体与着色器

`measure` 和 `text` 共用 DirectWrite 布局。`font_set.zig` 的 `font_files` 指定 Windows 字体目录下的文件，
正文和标题优先 Segoe UI Variable，中文使用微软雅黑，图标优先 Segoe Fluent Icons，等宽文本优先 Cascadia Mono。
只有出现缺字的布局才追加系统字体回退。排版最多缓存 24 个格式和 64 个短文本布局，长文本临时排版。
字形蒙版按需写入 R8 图集，最多四页，每页 512×512。复用旧页前先提交引用该页的批次。

`zig build shaders` 在 Windows 构建机上调用 `d3dcompiler_47` 编译 `ui.hlsl`，
生成一个顶点着色器和几何、纹理、字形三个像素着色器（Shader Model 4.0）。
DXBC 内嵌到程序，运行时无需分发 HLSL。修改每实例输入时，同步更新 `gpu.Quad` 的字段顺序与布局断言。
`zig build test` 使用真实 WARP 离屏纹理做像素检查，无需打开窗口。
