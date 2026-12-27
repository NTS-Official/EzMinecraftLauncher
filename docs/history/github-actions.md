# GitHub Actions 分平台构建与自动发版（2026-12-26）

## 工作流与权限

Windows 和 Linux 各自处理分支推送、拉取请求、手动运行及 Release 调用。两个平台均从 `build.zig.zon` 读取 Zig 版本，执行 `zig build test`，使用 `-Doptimize=small -Dcpu=baseline` 构建。版本检查和平台作业只读仓库。仅发布作业具有 `contents: write` 权限。

## 本地构建与打包

| 检查 | 结果 |
| --- | --- |
| 工作流 | actionlint 1.7.12 检查三份 YAML 通过。四个外部 Action 均固定到提交，已核对其输入参数。使用 Node.js 的路径匹配函数模拟了 10 组平台专属文件、共享资源、混合改动和纯文档改动，结果符合预期。 |
| Linux | openSUSE Tumbleweed、Zig 0.17.1，格式检查及全新本地缓存下的 13 项测试通过。使用 Ubuntu 24.04 的 GLFW 3.3.10 和 Plasma Wayland Protocols 1.10.0，预览构建 11/11 步通过。 |
| Linux 压缩包 | 可执行文件解压前后摘要一致，执行权限保留。Xvfb 1920 × 1080、Mesa llvmpipe 下，解压目录中的 `./emcl-linux-gl --check` 通过七页、交互、缩放、长列表和三层样例检查。 |
| Windows 压缩包 | 已列出 x86_64 Windows 的构建步骤。在 Linux 上用 PowerShell 7.4.19 和已有的 Windows x64 程序运行打包步骤。ZIP 中的 EXE、两份语言文件、LICENSE 和两份 EULA 与输入逐字节一致。 |

## 发布条件

本地执行工作流内的 Bash 脚本，用记录参数的函数代替 `gh`。校验覆盖以下情况。

- `v0.5.0-alpha.1` 与当前版本匹配，发布命令包含 `--prerelease`。测试版本 `1.2.3` 对应 `v1.2.3`，发布命令不带该选项。两组压缩包均通过 `sha256sum --check SHA256SUMS`。
- 版本为空或标签不匹配时，版本检查失败。
- 分别移除或损坏任一压缩包、移除 ZIP 中的中文语言文件、移除 tar.gz 中的程序时，脚本均在调用发布命令前退出。

验证范围限于本地环境。未运行 GitHub 托管作业、Windows 原生编译和 WARP 测试，未推送标签或创建 Release。
