param(
  [string]$Exe,
  [string]$TitleLike = "",
  [string]$Out = "shot.png",
  [int]$WaitMs = 1500,
  [int]$KillAfterMs = 0,
  [string]$Args = ""
)

Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class W {
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, System.Text.StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc p, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
}
"@

if ($Args -ne "") {
  $proc = Start-Process -FilePath $Exe -ArgumentList $Args -PassThru
} else {
  $proc = Start-Process -FilePath $Exe -PassThru
}
Start-Sleep -Milliseconds $WaitMs

# Prefer the visible top-level window owned by the process we just started: the
# console window of a Debug build also matches a substring title search.
$script:target = [IntPtr]::Zero
$script:best = -1
$script:pidWanted = [uint32]$proc.Id
$script:title = $TitleLike
$cb = [W+EnumProc]{
  param($h, $l)
  if (-not [W]::IsWindowVisible($h)) { return $true }
  $owner = [uint32]0
  $null = [W]::GetWindowThreadProcessId($h, [ref]$owner)
  if ($owner -ne $script:pidWanted) { return $true }
  $sb = New-Object System.Text.StringBuilder 512
  $null = [W]::GetWindowText($h, $sb, 512)
  $t = $sb.ToString()
  if ($t.Length -eq 0) { return $true }
  $titleOk = ($script:title -eq "") -or ($t -like "*$($script:title)*")
  if (-not $titleOk) { return $true }
  # A leftmost-child console has a path-like title; require the launcher title.
  if ($t.Length -gt $script:best) { $script:best = $t.Length; $script:target = $h }
  return $true
}
$null = [W]::EnumWindows($cb, [IntPtr]::Zero)
$target = $script:target
if ($target -eq [IntPtr]::Zero) {
  $proc.Refresh()
  $target = $proc.MainWindowHandle
}
if ($target -eq [IntPtr]::Zero) { Write-Output "no window found"; exit 1 }

$rect = New-Object W+RECT
$null = [W]::GetWindowRect($target, [ref]$rect)
$w = $rect.Right - $rect.Left
$h = $rect.Bottom - $rect.Top
$null = [W]::SetForegroundWindow($target)
Start-Sleep -Milliseconds 400
$bmp = New-Object System.Drawing.Bitmap $w, $h
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen($rect.Left, $rect.Top, 0, 0, (New-Object System.Drawing.Size $w, $h))
$bmp.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
$g.Dispose(); $bmp.Dispose()
if ($KillAfterMs -gt 0) {
  Start-Sleep -Milliseconds $KillAfterMs
  try { $proc.Kill() } catch {}
}
Write-Output "saved $Out ${w}x${h}"
