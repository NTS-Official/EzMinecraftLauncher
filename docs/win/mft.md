# platform/win/mft.zig

内存有界的只读 NTFS MFT 搜索：遍历卷上所有 MFT 记录，找出任意位置的
`java.exe` / `javaw.exe`。供设置页 Java 卡片的"扫描全部 NTFS（MFT）"手动触发。

## API

```zig
const cancel = std.atomic.Value(bool).init(false);
var result = try mft.scanWithCancel(allocator, &cancel);
// 简便形式（不取消）：mft.scan(allocator)
defer mft.deinitResult(allocator, &result);

for (result.candidates) |cand| try prober(cand.path);   // 已拼接 bin\java.exe
for (result.volume_outcomes) |v| ...;                   // 每卷状态
if (result.candidate_limit_reached) ...;                 // 达到候选上限
if (result.cancelled) ...;                               // 被取消
```

- `ScanResult`：`candidates`（候选路径，调用方持有）、`volume_outcomes`
  （每卷 `VolumeStatus`：ok / unsupported / cancelled / …）、
  `candidate_limit_reached`、`cancelled`、`drive_mask_error`。
- `cancel_requested`：指向共享的 `std.atomic.Value(bool)`，置 true 后
  在下一次同步 I/O 调用间隙停下（当前批次仍会返回）。
- `deinitResult(allocator, &result)`：释放全部候选路径。

## 行为与边界

- 只打开**已挂载的驱动器号 NTFS 卷**，`GENERIC_READ` + 共享读写打开卷句柄；
  不提升权限，不创建或改动 USN journal。
- 主循环：`FSCTL_ENUM_USN_DATA` 分批取 USN 记录（固定 64 KiB 缓冲，
  校验 USN V2 版本、USA fixup），匹配文件名恰好为 `java.exe` / `javaw.exe`
  的记录；记录数、路径长度（255 组件 / 64 层父深度 / 260 单元）均有上限。
- 候选路径解析：用 `FSCTL_GET_NTFS_FILE_RECORD` 从文件的父 FRN 逐级上溯
  拼完整路径（同样固定缓冲、同样有环与越界防护）。
- 全局候选上限 32（`MAX_CANDIDATES`）：命中第 33 个即停止扫描并标注
  `candidate_limit_reached`；最多 26 个驱动器号。
- 取消置位后尽快返回；扫描期间启动器关闭时由 UI 层先置取消再 join 线程。

返回的候选由调用方继续校验（`java.probeVersion` 读 `release` 元数据）并
去重（`java.sameInstallation`）后并入运行时列表（见
[docs/core/java.md](../core/java.md)）。
