# Windows 控件音效

在启动器的“设置 → 启动器行为 → 交互音效”中开启，默认关闭。应用使用 `@import("fluent").feedback`。每个进程保留一份地址固定的 `feedback.State`，输入分发时调用 `feedback.request(&state, cue)`，分发结束后调用 `try feedback.flush(&state, io, .enabled)`，不要在绘制时发声。

关闭开关时用 `.muted` 调用 `flush`，退出前调用 `feedback.deinit(&state, io)`。两者都会取消并等待后台任务退出。`flush` 可能同步返回启动任务失败；成功时和 `deinit` 一样返回 `?Failure`，非空表示上一次后台播放的 `cue` 和 `reason`，交给宿主记录。

| 事件 | `Cue` |
| --- | --- |
| 按钮、菜单项、开关等控件实际激活 | `.invoke` |
| 键盘或手柄确实移到了另一个控件 | `.focus`（鼠标悬停不播） |
| 弹层、飞出菜单或对话框出现 / 关闭 | `.show` / `.hide` |
| 返回上一页 | `.go_back` |
| 同一页内切到下一个 / 上一个面板 | `.move_next` / `.move_previous` |

同一轮输入按返回、面板切换、显示或关闭、激活、焦点的顺序取一个声音，同级保留最后一次请求。快速连续操作只保留一个未提交的请求。

## Windows 播放后端

`feedback` 在首次启用且有请求时启动 `std.Io.concurrent` 任务，独占一份 `win32.sound.Player`。读取文件和调用 `win32.sound.play` 都发生在该任务中。

播放器从系统 Windows 目录的 `Media\*_48000Hz.raw` 读取 48 kHz、16 位、单声道 PCM，在内存里补 WAV 头；焦点声依次使用 `Focus0` 到 `Focus4`。第一次有可用音效才从 System32 动态加载 `winmm.dll`，通过 `PlaySoundW` 异步提交。PCM 最多读取一秒的样本；后一请求会打断同进程的上一段 `PlaySoundW` 播放。该接口不提供空间音频、混音或单独的音量控制。

`play` 返回 `PlayError!void`；记录 `cue` 和错误名供排查，UI 继续交互。缺文件、格式不符、取消或提交被拒绝时不播放替代音。缺文件或格式不符不需要重试；临时读盘或提交失败可等下一次交互。若系统无法确认前一段已停止，播放器不会再提交，也不会覆盖或释放还可能被引用的缓冲区；`deinit` 会记录日志，可稍后再次调用。测试只验证系统文件、WAV 头和停止接口，不播放声音。

参考：[WinUI 音效指南](https://learn.microsoft.com/en-us/windows/apps/design/style/sound)、[ElementSoundPlayer](https://github.com/microsoft/microsoft-ui-xaml/blob/main/dxaml/xcp/dxaml/lib/ElementSoundPlayer.cpp)、[资源名与 PCM 格式](https://github.com/microsoft/microsoft-ui-xaml/blob/main/dxaml/xcp/dxaml/lib/ElementSoundPlayerService_Partial.h)、[系统资源路径](https://github.com/microsoft/microsoft-ui-xaml/blob/main/dxaml/xcp/dxaml/lib/ElementSoundPlayerService_Partial.cpp)、[WinUI Gallery 音效示例](https://github.com/microsoft/WinUI-Gallery/blob/main/WinUIGallery/Samples/Sound/SoundPage.xaml.cs)、[Win32 PlaySound](https://learn.microsoft.com/en-us/previous-versions/dd743680(v=vs.85))。
