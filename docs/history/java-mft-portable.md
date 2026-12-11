# Java 发现、MFT 深度搜索与 portable 存储

2026-12-03 完成。

- Java 探测改为读 JRE/JDK `release` 元数据（`JAVA_VERSION`，兼容 `1.x`），
  常规发现限定为环境变量 → PATH → Program Files 有界扫描；候选按安装目录
  身份去重（真实路径解析）。
- 新增 `src/platform/win/mft.zig`：内存有界的只读 NTFS MFT 搜索
  （`FSCTL_ENUM_USN_DATA` + 父目录 FRN 解析），供设置页手动触发，支持协作取消。
- 引入外部依赖 `jsonz` v0.11.0 替换全部 `std.json` 使用。
- 启动器数据目录默认 `%LOCALAPPDATA%\EzMinecraftLauncher`，可执行文件名含
  `portable` 时用 `<exe 目录>\data`。

验证：`zig fmt --check`、`zig build test`、`zig build` 通过。
