# core/auth

离线账户：由用户名生成本地会话。

## API

```zig
var session = try mcl.auth.offlineSession(allocator, "Notch");
defer mcl.auth.deinit(session, allocator);
// session.uuid:  "069a79f4-44e9-4726-a5be-fca90e2a1115"
// session.name:  "Notch"
```

- `offlineSession(allocator, name) !Session`：
  UUID = `MD5("OfflinePlayer:" + name)`，并按 Minecraft 离线算法把
  version/variant 位修正为 UUID v3 格式；空用户名或超过 16 字符分别报
  `error.EmptyUsername` / `error.UsernameTooLong`。
- `uuidForUsername(name, out *[36]u8)`：只取 UUID 字符串（带连字符）。
- `deinit(session, allocator)`：释放会话内的名字/UUID 拷贝。

`Session` 字段：`name`、`uuid`（36 字符连字符格式），供 `launch` 写入
游戏参数（`--username`、`--uuid`）。

仅支持离线模式，没有微软账号登录。
