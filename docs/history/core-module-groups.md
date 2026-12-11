# core 按职责分组重构

2026-12-10 完成。目标：参照 Prism Launcher / HMCL 的模块划分，把 `src/core`
按职责拆成组目录。

- `git mv` 全部文件进 `base/`（io、io_fs、win_fs、logging）、`storage/`
  （paths、config、instances）、`net/`（http、http_meta、mirror、download、
  scheduler）、`game/`（version、assets、natives、runtime）、`java/`、
  `auth/`、`launch/`（args、launch、pipeline）七个组；组内相对 import 更新。
- `src/core/root.zig` 保持平面导出，`mcl.*` 公开 API 不变，UI 与 main 无需改动。
- `docs/overview.md` core 目录树同步。

验证：157/157 单元测试、`zig fmt --check`、`zig build` 通过；`zig fmt` 顺带把
`@intFromEnum` 统一为 0.17 的 `@backingInt`。
