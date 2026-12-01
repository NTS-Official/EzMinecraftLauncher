param(
  [string]$TitleLike = "EzMinecraftLauncher",
  [string]$Out = "shot.png",
  [switch]$Screen
)

# Screenshots an already-running window (does not start anything).
Add-Type -AssemblyName System.Drawing
Add-Type @"
using System;using System.Runtime.InteropServices;
public class S {
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
  [DllImport("user32.dll")] public static extern bool EnumWindows(E p, IntPtr l);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, System.Text.StringBuilder s, int n);
  public delegate bool E(IntPtr h, IntPtr l);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
}
"@
$script:t = [IntPtr]::Zero
$script:exact = [IntPtr]::Zero
$cb = [S+E]{
  param($h, $l)
  if (-not [S]::IsWindowVisible($h)) { return $true }
  $sb = New-Object System.Text.StringBuilder 256
  $null = [S]::GetWindowText($h, $sb, 256)
  $t = $sb.ToString()
  if ($t -eq $TitleLike) { $script:exact = $h; return $true }
  # The Debug build's console window title starts with the exe path, so an
  # exact title match always wins over a substring match.
  if ($t -like "*$TitleLike*") { $script:t = $h }
  return $true
}
$null = [S]::EnumWindows($cb, [IntPtr]::Zero)
$h = if ($script:exact -ne [IntPtr]::Zero) { $script:exact } else { $script:t }
if ($h -eq [IntPtr]::Zero) { Write-Output "window not found"; exit 1 }
$r = New-Object S+RECT
$null = [S]::GetWindowRect($h, [ref]$r)
$w = $r.Right - $r.Left; $hh = $r.Bottom - $r.Top

$hwndTopmost = [IntPtr](-1)
$hwndNotTopmost = [IntPtr](-2)
$null = [S]::SetWindowPos($h, $hwndTopmost, 0, 0, 0, 0, 0x0001 -bor 0x0002 -bor 0x0010)  # NOSIZE|NOMOVE|NOACTIVATE
$null = [S]::SetForegroundWindow($h)
Start-Sleep -Milliseconds 350

$bmp = New-Object System.Drawing.Bitmap $w, $hh
$g = [System.Drawing.Graphics]::FromImage($bmp)
$hdc = $g.GetHdc()
$ok = [S]::PrintWindow($h, $hdc, 2)   # PW_RENDERFULLCONTENT
$g.ReleaseHdc($hdc)
if (-not $ok -or $Screen) {
  $g.CopyFromScreen($r.Left, $r.Top, 0, 0, (New-Object System.Drawing.Size $w, $hh))
}
$bmp.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
$g.Dispose(); $bmp.Dispose()
$null = [S]::SetWindowPos($h, $hwndNotTopmost, 0, 0, 0, 0, 0x0001 -bor 0x0002 -bor 0x0010)
Write-Output "saved $Out ${w}x${hh} printwindow=$ok"
