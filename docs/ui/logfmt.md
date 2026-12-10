# ui/winui3/logfmt.zig

日志时间戳解析，纯 std 实现，可直接单测。

- `parseStamp(line: []const u8) ?i64`：从日志行首解析 UTC 时间戳
  （`logging` 写入的 `HH:MM:SS.mmm` 格式），返回 epoch 毫秒；
  解析失败返回 null（原样显示该行）。
- `daysFromCivil(y, m, d) i64`：民用历天数（Howard Hinnant 算法），
  供日期 → epoch 换算。

日志页用它把 `launcher.log`（UTC 记录）的时间戳换算成本地时区显示；
换算失败或无时间戳的行按原样渲染。
