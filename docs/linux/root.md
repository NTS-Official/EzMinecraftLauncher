# Linux 界面与平台

EzMinecraftLauncher 的 Linux OpenGL 预览提供七个可交互页面，采用 [KDE 桌面交互规范](https://develop.kde.org/hig/)和 [Tokamak 视觉设计](https://nicco.love/tokamak/design/)。所有操作使用内存中的示例数据。预览不会下载游戏、执行 Java、修改磁盘上的实例或保存设置。退出后恢复三个示例实例和一个离线账户。

![启动页的实例列表、游戏详情与离线账户](preview.png)

## 环境准备

使用 Zig 0.17.1、桌面 OpenGL 3.3 Core、GLFW、Fontconfig、FreeType、HarfBuzz 和覆盖简体中文的字体。默认构建还需要 Wayland 开发包、`wayland-scanner` 和 Plasma Wayland 协议。新版本 KWin 的区域模糊需要 `wayland-protocols` 提供的 `ext-background-effect-v1.xml`。无需 Qt。

在 openSUSE Tumbleweed 上安装依赖。

```sh
sudo zypper install pkgconf-pkg-config glfw-devel Mesa-libGL-devel Mesa-dri \
    fontconfig-devel freetype2-devel harfbuzz-devel google-noto-sans-sc-fonts \
    wayland-devel wayland-protocols-devel plasma-wayland-protocols
pkg-config --modversion glfw3 gl freetype2 harfbuzz fontconfig wayland-client
fc-match 'sans:lang=zh-cn'
```

按显示协议安装 GLFW 运行库。WSLg 可使用两种协议。

```sh
# Wayland
sudo zypper install libwayland-client0 libwayland-cursor0 libwayland-egl1 libxkbcommon0 Mesa-libEGL1
# X11 / XWayland
sudo zypper install libX11-6 libXi6 libXcursor1 libXfixes3 libXinerama1 libXrandr2 libXrender1
```

## 构建和运行 OpenGL 预览

在仓库根目录执行。直接运行和检查使用构建缓存。

```sh
zig build run-linux-gl -Dlinux-gl=true
zig build run-linux-gl -Dlinux-gl=true -- --demo
zig build check-linux-gl -Dlinux-gl=true
zig build test
```

第一条命令打开七页预览。`--demo` 打开三层图形样例。单独检查样例时传入 `--demo --check`。Linux 上的 `zig build test` 无需显示服务和图形开发包。

安装独立可执行文件时使用以下命令。

```sh
zig build linux-gl -Dlinux-gl=true -Doptimize=small
./zig-out/bin/emcl-linux-gl
```

在 WSL 的 Windows 挂载盘上遇到 `PermissionDenied` 时，把本地缓存和安装目录放到 Linux 文件系统。

```sh
out=$(mktemp -d)
export ZIG_LOCAL_CACHE_DIR="$out/cache"
zig build linux-gl -Dlinux-gl=true --prefix "$out"
"$out/bin/emcl-linux-gl" --check
```

## 页面操作

| 页面 | 用法 |
| --- | --- |
| 启动 | 按名称或版本搜索实例，选中后查看版本、Java 和内存，切换账户。点击“启动游戏”模拟启动。准备阶段可取消，运行后可停止。切换页面后仍可用底栏结束任务。 |
| 管理 | 在右上角选实例。在常规设置里修改名称、内存、Java 和资源校验，或删除实例。其他标签可切换本地核心、模拟校验、启停示例模组、备份世界及查看隔离文件。 |
| 下载 | 选择远程版本或本地核心，可按正式版、预览版和版本号筛选。选择版本并确认名称，约三秒后模拟下载完成，本地核心及实例列表随之更新。本地已有的核心可直接新建实例。 |
| 账户 | 添加、重命名或删除离线账户，点击一行切换账户。名称不能为空或重复。删空后需添加账户才能启动。 |
| 调试 | 点击 JVM 参数进行编辑。筛选 INFO、WARN 日志或清空面板。运行期间显示模拟的 CPU、内存、线程数和运行时间。 |
| 关于 | 查看项目版本、许可、Zig 版本和当前 OpenGL 渲染器。 |
| 设置 | 选择跟随系统、浅色或深色，切换中英文和强调色，控制动效及创建后自动选择实例的行为。 |

灰色的微软登录和文件夹按钮不可用。实例和账户容量分别为 128 和 32。输入框最多保留 191 字节的完整 UTF-8 文本。

窗口默认 1080 × 720，最小 648 × 450。宽度小于 930 时左栏只保留图标，小于 792 时启动页分为列表和详情两层。点击左上角箭头或按 Alt+← 返回。滚轮或 Page Up / Page Down 滚动长列表。

F6 定位侧栏，Tab / Shift+Tab 或方向键移动焦点，Home / End 定位首尾，Enter 或空格确认。编辑框支持退格、Ctrl+A、Ctrl+C、Ctrl+X 和 Ctrl+V。弹窗内的焦点只在弹窗中移动。Escape 依次用于关闭浮层、退出输入、返回窄屏列表或退出预览。

## 桌面合成与偏好

启动及重新获得焦点时读取 `$XDG_CONFIG_HOME/kdeglobals`，默认路径为 `~/.config/kdeglobals`。支持窗口背景明暗、系统强调色、字体及动画时长系数。缺少配置时默认浅色。设置页的颜色和语言选择只在本次运行中有效。

在原生 Wayland 会话下使用 GLFW 3.4 或更高版本。启动时查看终端的 `Wayland blur` 一行，确认当前使用的协议。

| 启动日志 | 顶栏和底栏 | 构建时的协议文件 |
| --- | --- | --- |
| `ext-background-effect-v1` | 使用合成器提供的区域模糊 | 自动探测 `/usr/share/wayland-protocols/staging/ext-background-effect/ext-background-effect-v1.xml`。可用 `-Dbackground-protocol=/绝对路径/ext-background-effect-v1.xml` 指定文件。 |
| `KDE Blur v1` | 使用 KDE 区域模糊。有 Contrast v2 时同时提交 Frost 颜色，实际着色由合成器决定。 | 默认从 `/usr/share/plasma-wayland-protocols` 读取 `blur.xml` 和 `contrast.xml`。可用 `-Dkwin-protocols=/绝对路径` 指定目录。 |
| `off` | 使用不透明底色 | 可以用 `-Dkwin=false` 跳过所有 Wayland 绑定及其构建依赖。 |

启用 KWin 集成时始终需要 KDE 的两个 XML。缺少 `ext-background-effect-v1.xml` 时仍可构建 KDE Blur 版本。在系统设置中关闭模糊后，两栏会切换到不透明底色，重新启用即可恢复。X11 和 WSLg 也使用不透明底色。菜单与对话框的窗口内模糊由 OpenGL 绘制。

### 在 KDE Wayland 桌面检查显示效果

1. 用 `zig build run-linux-gl -Dlinux-gl=true` 打开预览，保持设置页的主题和强调色跟随系统。将窗口放在带有清晰纹理的背景上，检查顶栏和底栏下方的纹理是否模糊，正文应保持不透明。
2. 在系统设置中关闭再开启模糊，观察同一个窗口的两栏。切换到系统设置更改配色或字体，再切回预览，检查侧栏文字和主按钮。
3. 在显示设置中切换缩放比例，检查窗口四边、图标和底栏，再最大化并还原。比较截图时以当前窗口边框为准，缩放后窗口可能移动。

启动日志反映打开窗口时的协议状态。KWin 6.6.4 支持提交 Frost 颜色，单独切换 Frost 时未观察到额外着色。参见[桌面合成实测](../history/linux-tokamak.md#kwin-wayland-桌面合成)。

### Tokamak 实验桌面

仅在匹配的 Tokamak 桌面集成环境中使用随附的私有 XML，普通构建不绑定该协议。升级实验桌面后请用新版本的 XML 重新构建。

```sh
zig build run-linux-gl -Dlinux-gl=true \
    -Dtokamak-protocol=/opt/tokamak/share/plasma-wayland-protocols/org-kde-plasma-surface-effects-v1.xml
```

在桌面上启用 `focusveil`，将普通尺寸的窗口放在有明显纹理的背景上。`Tokamak surrounding filter requested: true` 表示已提交请求。切换到其他窗口再切回，观察窗口外缘的模糊和颜色衰减。最大化时合成器可省略该效果。参见[聚焦与失焦对照图](../history/linux-tokamak.md#tokamak-窗口外焦点效果)。

## 图形检查

`check-linux-gl` 需要图形会话。它检查七页帧缓冲、两栏和正文的透明度、字形、键盘与鼠标操作、模拟任务、不同尺寸、缩放、列表和三层样例，失败时返回非零退出码。设置 `EMCL_PREVIEW_SHOTS` 指向已有目录可导出 PPM 图片。同名文件会被覆盖。PPM 只包含应用绘制的 RGB 像素。检查桌面模糊和焦点效果时请截取整个桌面。

```sh
shots=$(mktemp -d)
EMCL_PREVIEW_SHOTS="$shots" XDG_SESSION_TYPE=x11 zig build check-linux-gl -Dlinux-gl=true
XDG_SESSION_TYPE=wayland zig build check-linux-gl -Dlinux-gl=true
LIBGL_ALWAYS_SOFTWARE=1 XDG_SESSION_TYPE=x11 zig build check-linux-gl -Dlinux-gl=true
```

## 在 WSLg 上验证窗口

在 WSL 终端中使用 WSLg 预设的 `DISPLAY`。如果 `gs -h` 列出了 `x11alpha`，可直接运行以下命令。

```sh
gs -q -sDEVICE=x11alpha -g480x180 -r72 -c '
0.07 0.12 0.18 setrgbcolor clippath fill
0.2 0.8 0.6 setrgbcolor 70 90 28 0 360 arc fill
1 setgray /Helvetica-Bold findfont 32 scalefont setfont
126 80 moveto (Hello, WSLg!) show showpage quit'
```

Windows 桌面会出现深蓝色窗口，内有绿色圆点和白色文字。回到终端按回车关闭窗口。此命令只运行 Linux 版 Ghostscript，无需启用 Windows 程序互操作。
