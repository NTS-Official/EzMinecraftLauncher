# ui/gnome 与 platform/linux

非 Windows 平台的占位模块根：`src/ui/gnome/` 与 `src/platform/linux/`
目前只包含空的模块根文件，声明未来的 GNOME / Linux 后端接入点。

- 当前发布目标是 Windows；`core` 分组全部是跨平台纯 std 代码
  （见 [docs/core/](../core/)），`platform/win` 才是 Windows 专属。
- core 通过 `mcl.io` 的注入使用 `std.Io`，不直接触碰平台 API，
  因此新增平台后端只需实现对应的 `platform/<os>` 与 `ui/<toolkit>` 层。
- 接入约定：与 `platform/win` 相同的职责划分——窗口/合成/渲染器在
  `platform`，页面与控件状态在 `ui`，二者之间只有 `renderer.Renderer`
  这类渲染原语接口。
