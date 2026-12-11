# core/java

本机 Java 运行时发现：读 JRE/JDK 的 `release` 元数据判定版本，绝不启动候选可执行文件。

## 发现范围

`scan` 的搜索范围是有界的：

1. `MCL_JAVA` 环境变量；
2. `JAVA_HOME`；
3. `PATH` 上名为 `java.exe` 的项；
4. `Program Files` / `Program Files (x86)` 下的常见厂商目录
   （Adoptium / GraalVM / Zulu / Microsoft / BellSoft），向下最多两层。

各项扫描均有条数上限（Program Files 128、厂商目录 32、PATH 128、
候选总数 32），防超界遍历。

## 核心 API

```zig
var runtimes = try mcl.java.scan(allocator);        // []Runtime，新版本在前
defer mcl.java.freeRuntimes(allocator, runtimes);

const java = try mcl.java.find(allocator, 25);       // 满足 major>=25 的最小运行时
defer java.deinit(allocator);
```

- `Runtime`：`path`（`bin\java.exe`）+ `major`；`Java`：同结构 + `compatible` 标记。
- `probeVersion(allocator, exe_path) ?u32`：读同目录的 `release` 文件取
  `JAVA_VERSION`（兼容 `21.0.2` / `25-ea` / 旧式 `1.x` 格式）；读不到返回 null。
- `fromPath(allocator, exe_path) !Java`：单路径探测并构造。
- `sameInstallation(allocator, left_exe, right_exe) !bool`：解析真实路径后按
  安装目录身份比较（大小写不敏感）——别名目录、`java.exe`/`javaw.exe`
  不会产生重复项。
- `find(allocator, required_major)`：优先级 `MCL_JAVA` → `JAVA_HOME` → `PATH` →
  扫描结果，在满足版本要求者中取最小运行时；找不到返回 `error.NoRuntime`。

## 与 UI 的配合

设置页 Java 卡片在常规发现之外提供 **NTFS MFT 深度搜索**
（`platform/win/mft.zig`，见 [docs/win/mft.md](../win/mft.md)）：
后台线程扫全卷，命中的候选逐个 `probeVersion` 校验、`sameInstallation` 去重后
并入检测结果列表，选择结果写入 `launcher.toml` 的 `[jvm] selected`。
