# 本地化：JSON 统一管理

2026-12-11 完成。目标：把 `src/ui/winui3/l10n.zig` 内写死的双语文案迁出代码，
由 `resources/i18n/*.json` 统一管理，并提供 schema 供校验与编辑器集成。

## 资源文件

- `resources/i18n/zh_cn.json` / `en_us.json`：扁平对象，键为 `Key` 枚举名，
  值为译文；占位符 `{0}`…`{9}`，字面花括号 `{{`/`}}`。
- `resources/schemas/i18n.schema.json`：draft 2020-12，枚举全键清单，
  `additionalProperties: false`（未知键拒绝），缺键允许（运行时回退内嵌表）。

## 实现

- `l10n.zig`：`Table` 双语言矩阵；`fillTable` 用 `jsonz` 解析进调用方 arena
  （错误形状→`InvalidJson`/`WrongShape`）；`text` 回退链
  当前语言→另一语言→枚举名；`substitute` 运行时填模板（无编译期格式串依赖，
  溢出截断返回前缀）；格式化自由函数签名不变，改为预格式化数字 + `render`。
- 内嵌副本：`@embedFile` 不能跨模块根目录，构建脚本把 JSON 复制进生成目录并配
  一个 `embedded.zig` 引用；启动优先读 exe 同目录 `resources/i18n/`，
  失败退回内嵌副本，再失败退回枚举名。
- `build.zig`：`zig-out` 安装 `resources/i18n/`；`main.zig` 启动时
  `l10n.boot(arena)`。
- 参数词序差异（如英译交换两参数位置）由各语言 JSON 模板的占位符编号表达。

## 验证

- `zig fmt --check`、`zig build test`（50/50 UI + 核心）、`zig build` 通过。
- `zig-out\bin\EzMinecraftLauncher.exe --help` 实测从 `zig-out/resources/i18n/`
  读 JSON 并输出中文用法（内嵌回退路径由单测覆盖）。
- 键/表对齐、占位符（定位、转义、越界原样、截断）、安装覆盖、缺键回退
  均有单测。
