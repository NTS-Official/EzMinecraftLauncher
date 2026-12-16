# EzMinecraftLauncher

[**English**](../../README.md) | 简体中文

> [!Warning]
>
> 看作者的心情，这个项目可能随时停止更新。

## 如果你是用户

Windows x64 版可以用离线账户安装和启动 Minecraft Java 原版 1.0～26.x 正式版。缺少 Java 时，主页可以按实例下载对应版本。暂不支持模组加载器和微软登录。

启动器还在开发中，建议先用独立目录试用。见[使用说明](docs/overview.md)和[实测版本](docs/history/vanilla-versions.md)。

看到这里你还不离开，想必一定是抱着猎奇的心理来的吧……？

_想要赤石的可以来尝试。_

## 理念

**首先，作者非常厌恶捆绑浏览器或是一大坨运行时的做法：**

- NexaCL 是一坨完整的 Electron，这是作者最为讨厌的方式；
- SJMCL 使用 Tauri，半步浏览器，运行时会拉起一个系统的 Webview；
- HMCL 使用 JavaFX，虽然启动的目标 MCJE 本身就需求 Java 算是省去了捆绑运行时，但是资源占用不太美好；
- PrismLauncher 使用 Qt，因此安装也会携带一些 Qt 的组件，但作者无疑是欣赏其轻量的理念的；
- CialloMCLauncher 使用 .NET（没错你需要安装 .NET 运行时）的 Avalonia 框架，且其作者使用了一些 trick 来降低面板上的占用，作者也是较为鄙视（这种刷分行为）的。

Windows 版直接用 [Direct3D 11 和 DirectWrite](docs/win/renderer.md) 绘制界面，通过 DirectComposition 叠在系统背景上。

**其次，作者希望 UI/UX 是“自然从系统中生发”的，而不是跨平台共用一套标准（尽管拥有做的更美观的潜力）。
因此作者希望为不同平台深度定制其自己的界面体验：**

- Windows: Fluent design / WinUI 3 （已实现）
- Linux: GNOME / GTK （计划中）
- Android: Material You 3 & Monet Palette （大饼）

**最后，作者不追求在功能的花哨上能比得过其他启动器，但是在功能的深度调优上一定要做出一点行动。**
因此在后端实现上，作者针对一些平台特色和自己的理解进行了（_至少比其他启动器_）更加深度的优化，例如：

- 在 Windows 的 NTFS 文件系统环境下，搜寻 JRE 可以通过直接读取该逻辑卷的 `$MFT` 数据并寻找特定结构的文件夹来实现，**以此发现藏在犄角旮旯的 JRE**。
- 计划通过统一的抽象与特定的组织方式，使启动器可以支持不同系启动器的实例文件组织方式，包括 MultiMC 系、PCL/HMCL 版本隔离系、官方启动器系、Relauncher Cleanroom/Outlands 系。（未实现）

## 技术总览

详见[此处](docs\overview.md)。

## 鸣谢

本启动器的制作过程中，参考了如下优秀实践案例：

- [PrismLauncher](https://github.com/PrismLauncher/PrismLauncher)
- [HMCL](https://github.com/HMCL-dev/HMCL)
- [SJMCL](https://github.com/UNIkeEN/SJMCL)
