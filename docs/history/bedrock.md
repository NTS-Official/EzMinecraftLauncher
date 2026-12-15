# Windows 基岩版：查询和启动（2026-12-15）

仅操作当前 Windows 用户已经注册的游戏。命令行可单独使用，不依赖启动器的 Java、账户或游戏根目录。

```powershell
$exe = '.\zig-out\bin\EzMinecraftLauncher.exe'
& $exe --list-bedrock | Out-Host
& $exe --launch-bedrock | Out-Host           # 正式版，也可显式写 release
& $exe --launch-bedrock preview | Out-Host   # 仅在装有 Preview 时使用
```

`--list-bedrock` 按渠道输出 Windows 包版本和应用 ID。包版本与游戏内显示的版本号可能不同。`--launch-bedrock` 按渠道启动，缺少所选渠道时返回 1，不切到另一渠道。暂不提供包安装、版本切换、实例隔离或存档管理。

## 平台接口

`win32.bedrock.find(channel)` 通过 `FindPackagesByPackageFamily` 查询主包，使用 `PackageIdFromFullName` 读取四段版本号、`GetPackageApplicationIds` 读取应用 ID。未安装返回 `null`；多个主包、多个入口或应用 ID 与渠道不符时返回错误。

`win32.bedrock.launch(channel)` 通过 `IApplicationActivationManager.ActivateApplication` 激活系统已登记的入口。返回的 PID 仅用于诊断，不能据此判断游戏是否已退出。

## 本机结果

正式版 `1.26.7003.0` 的应用 ID 为 `Microsoft.MinecraftUWP_8wekyb3d8bbwe!Game`，与 Windows 包清单、开始菜单一致。激活返回 PID 42968，实际游戏进程 `Minecraft.Windows.exe` 的 PID 为 42724。确认出现标题为 Minecraft 的可见窗口，收到 `WM_CLOSE` 后自行退出。未进入世界。

本机未安装 Preview，验证了中英文未安装提示及退出码。未实测 Preview 或旧 UWP 版启动。Zig 0.17.1 新缓存运行 `zig build test`，335 项通过。ReleaseSmall 构建通过。
