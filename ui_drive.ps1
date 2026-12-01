param(
  [string]$Out = "E:\EzMinecraftLauncher\shots\click-test.png",
  [int]$WaitMs = 1500,
  [switch]$KeepAlive
)

# Drives the custom-painted launcher window through synthesized messages:
# click the version field, clear it, type 26.3, click 启动游戏, screenshot.
Add-Type -AssemblyName System.Drawing
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class D {
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr h, ref POINT p);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc p, IntPtr l);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, System.Text.StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
}
"@

$proc = Get-Process EzMinecraftLauncher -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $proc) {
  $proc = Start-Process -FilePath "E:\EzMinecraftLauncher\zig-out\bin\EzMinecraftLauncher.exe" -PassThru
  Start-Sleep -Milliseconds 2000
}
$script:wanted = [uint32]$proc.Id
$script:hwnd = [IntPtr]::Zero
$cb = [D+EnumProc]{
  param($h, $l)
  if (-not [D]::IsWindowVisible($h)) { return $true }
  $owner = [uint32]0
  $null = [D]::GetWindowThreadProcessId($h, [ref]$owner)
  if ($owner -ne $script:wanted) { return $true }
  $sb = New-Object System.Text.StringBuilder 256
  $null = [D]::GetWindowText($h, $sb, 256)
  if ($sb.ToString() -eq "EzMinecraftLauncher") { $script:hwnd = $h }
  return $true
}
$null = [D]::EnumWindows($cb, [IntPtr]::Zero)
$hwnd = $script:hwnd
if ($hwnd -eq [IntPtr]::Zero) { Write-Output "window not found"; exit 1 }

$wr = New-Object D+RECT
$null = [D]::GetWindowRect($hwnd, [ref]$wr)
$origin = New-Object D+POINT
$null = [D]::ClientToScreen($hwnd, [ref]$origin)
$fx = $origin.X - $wr.Left
$fy = $origin.Y - $wr.Top
Write-Output "window=$($wr.Right-$wr.Left)x$($wr.Bottom-$wr.Top) frame=($fx,$fy)"

# Client coordinates of the controls, mirrored from Layout.compute at 1.5 scale
# (the design size is 960x640 and this display runs at 150%).
$u = 1.5
$margin = 18 * $u
$versionFieldX = $margin + 60 * $u + 100 * $u
$versionFieldY = $margin + 30 * $u + 70 * $u
$launchX = $margin + 60 * $u + 34 * $u
$launchY = $versionFieldY + 32 * $u + 24 * $u + 17 * $u

function Click([int]$cx, [int]$cy) {
  $lp = [IntPtr](($cy -shl 16) -bor ($cx -band 0xFFFF))
  $null = [D]::PostMessage($hwnd, 0x0200, [IntPtr]::Zero, $lp)          # WM_MOUSEMOVE
  $null = [D]::PostMessage($hwnd, 0x0201, [IntPtr]1, $lp)               # WM_LBUTTONDOWN
  $null = [D]::PostMessage($hwnd, 0x0202, [IntPtr]::Zero, $lp)          # WM_LBUTTONUP
}

function ClearAndType([string]$text) {
  for ($i = 0; $i -lt 40; $i++) {
    $null = [D]::PostMessage($hwnd, 0x0100, [IntPtr]0x08, [IntPtr]0)    # VK_BACK
  }
  foreach ($ch in $text.ToCharArray()) {
    $null = [D]::PostMessage($hwnd, 0x0102, [IntPtr][int][char]$ch, [IntPtr]1)  # WM_CHAR
  }
}

$null = [D]::SetForegroundWindow($hwnd)
Start-Sleep -Milliseconds 300

Click ([int]$versionFieldX) ([int]$versionFieldY)
Start-Sleep -Milliseconds 200
ClearAndType "26.3"
Start-Sleep -Milliseconds 300

$bmp = New-Object System.Drawing.Bitmap ($wr.Right - $wr.Left), ($wr.Bottom - $wr.Top)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen($wr.Left, $wr.Top, 0, 0, (New-Object System.Drawing.Size ($wr.Right - $wr.Left), ($wr.Bottom - $wr.Top)))
$bmp.Save($Out.Replace('.png', '-typed.png'), [System.Drawing.Imaging.ImageFormat]::Png)
$g.Dispose(); $bmp.Dispose()
Write-Output "typed screenshot saved"

Click ([int]$launchX) ([int]$launchY)
Start-Sleep -Milliseconds $WaitMs

$bmp = New-Object System.Drawing.Bitmap ($wr.Right - $wr.Left), ($wr.Bottom - $wr.Top)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen($wr.Left, $wr.Top, 0, 0, (New-Object System.Drawing.Size ($wr.Right - $wr.Left), ($wr.Bottom - $wr.Top)))
$bmp.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
$g.Dispose(); $bmp.Dispose()
Write-Output "saved $Out"
