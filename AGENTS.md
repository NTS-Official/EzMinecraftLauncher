# Zig 编程约束

本文件定义了 AI Coding Agent 在本仓库中编写、重构和审查 Zig 代码时必须严格遵守的硬性规范。目标工具链为 **Zig >= 0.17.0**，架构范式强制采用 **函数式（Functional）+ 面向数据（DAP / Data-Oriented）+ 过程式（Procedural）** 的混合风格，**严格禁止面向对象（OOP）风格**。

---

## 1. 核心范式铁律（范式优先级与红线）

在设计与实现任何模块时，按以下原则决策：

1. **过程式骨架（Procedural Backbone）**：控制流保持线性、扁平、显式。使用清晰的自由函数、显式循环（`for` / `while`）、早返回（early return）以及显式传递的上下文参数（`Allocator`、`std.Io`、数据切片）。
2. **函数式内核（Functional Core）**：计算与转换逻辑尽量写成纯函数。输入默认不可变（`const` / `[]const T`），副作用（分配、I/O、状态写入）推到调用链最外层；用代数数据类型（`enum` / `union(enum)`）配合穷尽 `switch` 驱动分支。
3. **面向数据布局（DAP / Data-Oriented）**：围绕真实数据的内存布局、访问频率和批量变换设计结构，而非围绕抽象的“业务对象”。数据与行为严格分离。
4. **零 OOP 红线（Zero OOP）**：禁止在 Zig 中模拟类、继承、封装隐藏、虚表多态或富领域对象。

### 明确禁止的 OOP 反模式（MUST NOT）

| 禁止模式                                              | 为什么禁止                                        | 正确替代方案                                                                |
| :---------------------------------------------------- | :------------------------------------------------ | :-------------------------------------------------------------------------- |
| 把 `struct` 当 `class` 堆砌大量 `self` 方法           | 混淆数据与行为，诱导隐式状态耦合                  | 保持 `struct` 为纯数据载体，用模块级自由函数处理数据                        |
| 模拟继承、Mixin 或深层嵌套组合转发                    | 增加间接层，破坏数据局部性与可读性                | 扁平结构体 + 显式字段组合 + `union(enum)` 标签联合                          |
| 滥用 `anyopaque` + 手写 VTable 运行时多态             | 隐藏控制流、阻碍内联、增加间接跳转开销            | 编译期 `comptime` 泛型，或封闭集合的 `union(enum)` + 穷尽 `switch`          |
| 在结构体中隐藏 `Allocator` / `std.Io`（Managed 风格） | 隐藏资源所有权与分配副作用，违背 Zig 显式控制哲学 | Unmanaged 数据结构，调用点显式传入 `gpa: std.mem.Allocator` 与 `io: std.Io` |
| Getter / Setter 样板与“信息隐藏”包装                  | 无意义样板代码，掩盖内存布局                      | 直接暴露透明字段，用 `const` 指针/切片约束只读访问                          |
| 全局可变单例（`var global_ctx`）与隐式状态机          | 破坏可测试性与并发安全，产生隐式依赖              | 在 `main` 或顶层显式构造状态并按参数传递                                    |

> **唯一例外**：仅在实现 Zig 标准库既有接口协议（如 `std.mem.Allocator`、`std.Io.Writer` / `std.Io.Reader`）或必须跨 ABI/动态插件边界时，才允许使用显式接口表；结构体上仅保留极少数贴合标准库习惯的最小生命周期辅助（如 `deinit`），业务操作一律写成自由函数。

---

## 2. 面向数据（DAP / DOD）设计规范

1. **优先 SoA（Struct of Arrays），慎用 AoS 指针网**
   - 对高频批量遍历的同构数据，优先使用 `std.MultiArrayList(T)` 或显式平行切片（如 `positions: []Vec3`, `velocities: []Vec3`），将冷热字段分离，提高 CPU Cache 命中率与 SIMD 向量化友好度。
   - 仅当字段几乎总是同时访问且体积极小时，才使用连续 AoS 切片（`[]const Item`）。
2. **用句柄/索引代替裸指针引用**
   - 实体间引用优先使用紧凑整数索引（如 `u32`）或带代际校验的句柄 `packed struct(u64) { index: u32, gen: u32 }`，存储于连续数组/池中；禁止构建堆上零散 `create`/`destroy` 出来的指针图。
3. **批量流水线变换（Batch Transformation）**
   - 函数优先接收切片（`[]const In` → `[]Out`）进行批处理，而不是在循环内部逐个对象触发复杂状态回调。
4. **显式内存布局与对齐**
   - 涉及 FFI、二进制协议或 GPU/硬件缓冲时，显式使用 `extern struct` 或 `packed struct`，并用 `comptime` `assert(@sizeOf(T) == ...)` 锁定布局；避免依赖编译器默认重排。

---

## 3. 函数式与过程式编码细则

### 函数式约束

- **默认不可变**：凡是不需要修改的绑定一律用 `const`，切片参数默认 `[]const T`，指针默认 `*const T`。
- **表达式导向**：优先利用 Zig 的 `if` 表达式、`switch` 表达式与带标签块（`const val = blk: { ... break :blk res; };`）初始化 `const` 变量，减少先声明 `var x = undefined;` 再赋值的写法。
- **穷尽模式匹配**：对 `enum` 和 `union(enum)` 使用穷尽 `switch`，尽量避免用 `else =>` 吞掉未来新增的变体。
- **显式错误与缺失**：使用 `?T` 和 `!T` 表达可空与可失败；禁止用魔法数字（如 `-1`、`0`）表示错误，禁止无依据的 `.?` 或 `catch unreachable`（除非在紧邻位置有不变量证明或注释说明）。

### 过程式约束

- **扁平控制流**：通过前置守卫（guard clause）和早返回减少嵌套层级，函数嵌套深度尽量不超过 3 层。
- **资源获取即登记清理**：`defer` 和 `errdefer` 必须紧跟在资源申请语句之后。
- **模块即命名空间**：每个 `.zig` 文件本身就是一个结构体命名空间，直接导出类型定义与操作该类型的自由函数。

### 风格对比示例（Zig >= 0.17）

```zig
// 禁止（OOP 风格：隐藏 allocator、在 struct 上堆砌状态变更方法）
pub const ParticleSystemBad = struct {
    allocator: std.mem.Allocator,
    particles: std.ArrayListUnmanaged(Particle),

    pub fn updateAll(self: *ParticleSystemBad, dt: f32) void {
        for (self.particles.items) |*p| p.integrate(dt);
    }
};

// 推荐（函数式 + 面向数据 SoA + 过程式自由函数）
pub const ParticleData = struct {
    pos_x: []f32,
    pos_y: []f32,
    vel_x: []const f32,
    vel_y: []const f32,
};

/// 纯数学变换：单步积分（无副作用）
pub fn integrateAxis(pos: f32, vel: f32, dt: f32) f32 {
    return pos + vel * dt;
}

/// 过程式批量变换：显式输入输出、连续内存遍历
pub fn stepParticles(data: ParticleData, dt: f32) void {
    std.debug.assert(data.pos_x.len == data.vel_x.len);
    std.debug.assert(data.pos_y.len == data.vel_y.len);

    for (data.pos_x, data.vel_x) |*px, vx| {
        px.* = integrateAxis(px.*, vx, dt);
    }
    for (data.pos_y, data.vel_y) |*py, vy| {
        py.* = integrateAxis(py.*, vy, dt);
    }
}
```

---

## 4. Zig >= 0.17 强制语法与标准库规范（防过时 API）

AI Agent 极易凭旧记忆生成 Zig 0.11–0.16 的失效代码。以下条目基于 [Zig 0.17.0 Release Notes](https://ziglang.org/download/0.17.0/release-notes.html)、[Zig 0.16.0 Release Notes](https://ziglang.org/download/0.16.0/release-notes.html) 与 [Zig 0.17 变更对照](https://www.ziglang.in/learn/getting-started/zig-0-17/)，**必须严格遵守**：

### 4.1 入口函数与显式 `std.Io`（0.16+ / 0.17+）

- 入口必须采用 Juicy Main：`pub fn main(init: std.process.Init) !void`。
- 从 `init` 获取并向下显式传递：`init.io`（I/O 实例）、`init.gpa`（通用分配器）、`init.arena.allocator()`（进程级 Arena）。测试中使用 `std.testing.io` 与 `std.testing.allocator`。
- 所有文件、目录、网络、定时器、异步任务与同步原语均通过 `std.Io` 调用（如 `std.Io.Dir.cwd().openFile(io, path, .{})`、`std.Io.File.stdout().writerStreaming(io, &buf)`、`std.Io.Group`、`std.Io.Mutex`）；**禁止**使用已废弃的旧式 `std.fs` 隐式 I/O 或旧无缓冲 Writer。
- 文件打开/创建选项使用 `std.Io.Dir.OpenFileOptions` 与 `std.Io.Dir.CreateFileOptions`（不再位于 `std.Io.File` 下）。

### 4.2 语言级移除与新增内建函数（0.17 必检）

| 场景                    | 禁止的旧写法（0.16 及以前）                         | 必须使用的 Zig >= 0.17 写法                                                          |
| :---------------------- | :-------------------------------------------------- | :----------------------------------------------------------------------------------- |
| 数组重复                | `"-" ** 12`                                         | `const rule: [12]u8 = @splat('-');`                                                  |
| 错误清理捕获            | `errdefer \|err\| log(err);`                        | 在调用点 `catch \|err\| { log(err); return err; }`（不带捕获的纯 `errdefer` 仍可用） |
| 枚举/压缩结构与整数互转 | `@intFromEnum` / `@enumFromInt`                     | `@backingInt(val)` / `@fromBackingInt(int_val)`                                      |
| 向上整除                | 手写 `(a + b - 1) / b`                              | `@divCeil(a, b)`（保证除数非零）或 `std.math.divCeil`                                |
| 空值与零宽类型          | `void{}`、`i0`                                      | `{}`、`u0`                                                                           |
| C 头文件互操作          | `@cImport` / `@cInclude` / `@cDefine`               | 在 `build.zig` 中使用 `b.addTranslateC` / `translate-c` 外部包生成模块并 `@import`   |
| 链接属性                | `.internal`、`.link_once`                           | `.weak` 等 0.17 有效链接类型                                                         |
| 声明反射                | 假定 `@hasDecl` 可探测私有声明                      | 注意 `@hasDecl` 仅对 `pub` 声明返回 `true`                                           |
| `@bitCast` 限制         | 对 `extern struct` / `extern union` 直接 `@bitCast` | 改用指针 `@ptrCast` 或重构类型；对数组/向量使用 `@bitCast` 时必须核对 0.17 语义      |

### 4.3 标准库与 `comptime` 反射变更（0.17 必检）

| 领域                     | 禁止的旧写法                                                               | 必须使用的 Zig >= 0.17 写法                                                                                                 |
| :----------------------- | :------------------------------------------------------------------------- | :-------------------------------------------------------------------------------------------------------------------------- |
| 编译器元类型命名空间     | `std.builtin.Type`、`std.builtin.OptimizeMode`、`builtin.os`               | `std.lang.Type`、`std.lang.Optimize`、`builtin.target.os`（`cpu`/`abi`/`object_format` 同理）                               |
| 构建模式枚举             | `builtin.mode == .Debug` / `.ReleaseFast`                                  | `builtin.optimize == .debug` / `.safe` / `.fast` / `.small`；安全检查查询用 `std.lang.Optimize.runtimeSafety`               |
| `@typeInfo` 反射（SoA）  | `info.fields[i].name`、`std.meta.fields`、`std.meta.Int`、`std.meta.Tuple` | `info.field_names[i]`、`info.field_types[i]`、`info.field_attrs[i]`、`e.field_values[i]`、`decl_names[i]`、`@Int`、`@Tuple` |
| 调试/安全分配器          | `std.heap.DebugAllocator(.{})`                                             | `std.heap.SafeAllocator.init(backing, .{})`（`deinit()` 返回泄漏计数 `usize`）                                              |
| 栈优先回退分配器         | `std.heap.stackFallback(size, gpa)`                                        | `std.heap.BufferFirstAllocator.init(&stack_buf, gpa)`                                                                       |
| 内存格式化与拷贝         | `std.fmt.allocPrint`、`std.fmt.bufPrint`、`bufPrintZ`、`dupeZ`             | `gpa.print(...)`、`std.mem.print(&buf, ...)`、`std.mem.printSentinel`、`gpa.dupeSentinel`                                   |
| `ArrayList`（Unmanaged） | `list.getLast()` / `list.getLastOrNull()`                                  | `list.last()`（返回 `?T`）                                                                                                  |
| 位集合初始化             | `StaticBitSet(N).initEmpty()` / `DynamicBitSetUnmanaged`                   | `var bs: std.bit_set.Static(N) = .empty;` / `std.bit_set.Dynamic`（或 `.full`）                                             |
| **静默语义陷阱**         | `std.mem.containsAtLeastScalar(T, slice, count, elem)`                     | `std.mem.containsAtLeastScalar(T, slice, elem, count)`（**先元素、后计数**，旧顺序仍能编译但结果错误！）                    |
| GPU / SPIR-V             | `std.gpu`                                                                  | `std.spirv`（并可使用 `@SpirvType`）                                                                                        |

### 4.4 构建系统规范（`build.zig` >= 0.17）

- 0.17 将 Build System 拆分为 **Configurer** 与 **Maker** 进程，**禁止**编写自定义 `makeFn` 构建步骤；需自定义构建逻辑时，编写独立 Zig 小工具并通过 `b.addExecutable` + `b.addRunArtifact` 执行。
- 透传命令行参数使用 `run_cmd.addPassthruArgs()`，**禁止**使用已移除的 `if (b.args) |args| run_cmd.addArgs(args)`。
- 项目根路径使用 `b.root`（禁止 `b.build_root`、`b.pathFromRoot()`、`b.getInstallPath()`）；延迟依赖与可失败运行使用 `b.dependencyLazy`、`b.runFallible`。
- 构建模式判断使用小写 `.debug` / `.safe` / `.fast` / `.small`。

---

## 5. 内存管理、并发与命名约定

1. **分配器策略**
   - 长期独立生命周期的数据使用 `gpa`（调试/安全模式下由 `SafeAllocator` 兜底检测泄漏）。
   - 短暂批次/单帧/解析期临时数据优先使用局部 `std.heap.ArenaAllocator`（结束时一次性 `deinit()`）或 `std.heap.FixedBufferAllocator` / `std.heap.BufferFirstAllocator`。
   - 禁止在热循环内做无界小对象堆分配；容量可预估时提前 `ensureTotalCapacity` / `initCapacity`。
2. **并发与同步**
   - 优先通过 `std.Io.Group`、`std.Io.async`、`std.Io.Mutex` 等 `std.Io` 原语组织并发任务，并用 `errdefer group.cancel(io)` 保证取消安全。
3. **Zig 官方命名风格**
   - 类型（`struct` / `enum` / `union` / 返回 `type` 的函数）：`PascalCase`。
   - 普通函数与方法：`camelCase`。
   - 变量、常量、参数、字段、文件名：`snake_case`（若文件本身导出为单一顶层类型则可按需用 `PascalCase.zig`，但在纯过程式/DAP 风格下优先使用小写 `snake_case.zig` 模块名）。
   - 代码提交前必须符合 `zig fmt` 格式标准。

---

## 6. 注释与文档规范

1. 文档中**不允许出现**有关此前的尝试、用户的要求和为了解释而解释的内容，仅记录用法。
2. 代码注释中可以出现此前的尝试，但不能出现用户的要求。
3. 完成每轮的更改后，将**当前要求的实施进度**记录到 `PROCESS.md` 中，并将最终用法组织好语言写入文档 `docs\` 中。
   `docs\` 根据已有的层级和分块来组织。

```text
docs\
   core\
   ui\
   linux\
   win\
overview.md
```

4. 历史完成的实施进度全部记录到 `docs\history` 中，按照功能/修复的部分和不同进行分块撰写。

## 7. Agent 提交前自检清单（MANDATORY）

在输出或修改任何 Zig 代码前，Agent 必须逐项核对：

- [ ] **零 OOP 检查**：没有模拟类继承、没有把业务逻辑堆成对象方法、没有隐式持有 `Allocator`/`Io` 的 Managed 业务对象、没有无必要的 VTable/`anyopaque` 动态分发。
- [ ] **DAP / 函数式 / 过程式检查**：数据与行为分离；高频集合优先 SoA 或连续切片；纯计算函数无副作用且参数默认 `const`；控制流扁平且 `switch` 穷尽。
- [ ] **Zig >= 0.17 语法检查**：未使用 `**`、`errdefer |err|`、`void{}`、`i0`、`@cImport`、`@intFromEnum`/`@enumFromInt`、`std.builtin.*`、`builtin.mode == .Debug`、`@typeInfo(...).fields`、`DebugAllocator`、`stackFallback`、`std.fmt.allocPrint`/`bufPrint`、`.initEmpty()`、`b.args` 或自定义 `makeFn`。
- [ ] **静默陷阱检查**：已复核 `std.mem.containsAtLeastScalar` 参数顺序（先元素、后计数）以及数组/向量上的 `@bitCast` 语义。
- [ ] **验证与测试**：若环境具备 `zig` 工具链，已运行 `zig fmt --check` 与 `zig build test`，确保在 `SafeAllocator` / `std.testing.allocator` 下零编译错误、零内存泄漏。
