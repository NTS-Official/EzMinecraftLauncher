# ui/fluent/text_field.zig

```zig
const ui = @import("fluent");
var field = ui.text_field.TextField.init("");
field.insertSlice("Hello");
field.backspace();
const text = field.slice(); // Hell
```

字段使用 256 字节内联缓冲。`init` 和 `set` 的文本应在容量内；`insert` 用于单字节，`insertSlice` 插入完整 UTF-8 片段，剩余容量不足时不插入。`slice()` 借用当前内容，`toInt()` 按十进制解析为 `?u32`。

`prevBoundary` / `nextBoundary`、`backspace` / `deleteForward` 以 UTF-8 码点为单位。接收 `WM_CHAR` 时将 UTF-16 码元和宿主持有的 `*?u16` 传给 `insertCodeUnit`，配对后再写入补充平面字符。焦点切换时清空未配对的高代理项。
