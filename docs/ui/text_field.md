# ui/winui3/text_field.zig

单行文本编辑缓冲：UTF-8 边界安全的插入/删除/移动，纯 std 实现，可直接单测。

```zig
var tf = text_field.TextField.init();      // 容量 256 字节
tf.insert("Hello");
tf.backspace();                            // "Hell"
const view = tf.slice();
```

- `slice()`：当前内容（UTF-8）。
- `insert(text)` / `insertSlice(...)`：在光标处插入，容量钳制（截断而非报错）。
- `backspace()` / `deleteForward()`：按**字形**删除——跳过代理对与组合序列，
  一个退格键删掉一个可见字符。
- `prevBoundary()` / `nextBoundary()`：光标按字形左右移动。
- `toInt()`：内容解析为整数（版本号字段用）。
- `insertCodeUnit(unit: u16, pending: *?u16)`：喂入 WM_CHAR 的 UTF-16 码元，
  内部维护待配对的代理项，因此中文（代理对）与 BMP 字符都能正常输入。

编辑状态（光标、焦点、选中）由持有方管理；本模块只管内容缓冲。
