# Runs the preview build page by page, drives it with real mouse input and captures the popup.
# Used by windows-preview.yml.
Add-Type -AssemblyName System.Drawing, System.Windows.Forms
Add-Type -Namespace Win -Name Mouse -MemberDefinition @'

[DllImport("user32.dll")] public static extern void mouse_event(uint flags, int dx, int dy, uint data, System.UIntPtr extra);
'@
$shots = Resolve-Path ../shots
try { Set-DisplayResolution -Width 1920 -Height 1080 -Force; Start-Sleep 2 } catch { "resolution: $_" }
(New-Object -ComObject Shell.Application).MinimizeAll()
$screen = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
"screen: $screen" | Tee-Object "$shots/run.log"

function Shot($name) {
  $image = New-Object System.Drawing.Bitmap $screen.Width, $screen.Height
  [System.Drawing.Graphics]::FromImage($image).CopyFromScreen($screen.Location, [System.Drawing.Point]::Empty, $screen.Size)
  $image.Save("$shots/$name.png")
}
function Press { [Win.Mouse]::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero); Start-Sleep -Milliseconds 80 }
function Release { [Win.Mouse]::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero); Start-Sleep -Milliseconds 80 }
# Injected as real input: SetCursorPos alone moves the cursor without pointer events.
function MoveTo($x, $y) {
  $ax = [int](($x + 0.5) * 65536 / $screen.Width); $ay = [int](($y + 0.5) * 65536 / $screen.Height)
  [Win.Mouse]::mouse_event(0x8001, $ax, $ay, 0, [UIntPtr]::Zero); Start-Sleep -Milliseconds 40
}
function Click($x, $y) { MoveTo $x $y; Press; Release; Start-Sleep -Milliseconds 900 }
function DragTo($x1, $y1, $x2, $y2, $midShot) {
  MoveTo $x1 $y1; Press
  foreach ($i in 1..12) { MoveTo ([int]($x1 + ($x2 - $x1) * $i / 12)) ([int]($y1 + ($y2 - $y1) * $i / 12)) }
  Start-Sleep -Milliseconds 500
  if ($midShot) { Shot $midShot }
  Release; Start-Sleep -Milliseconds 700
}
function Open($page, $theme) {
  $env:UF_PREVIEW = $page; $env:UF_THEME = $theme
  MoveTo 20 700
  $script:app = Start-Process "$shots/preview.exe" -PassThru
  Start-Sleep 7
}
function Close($name) {
  "$name running=$(-not $app.HasExited) exit=$($app.ExitCode)" | Tee-Object -Append "$shots/run.log"
  if (-not $app.HasExited) { Stop-Process $app -Force }
  Start-Sleep 1
}

# A few real events through the extension's local endpoint.
Open 'home' 'light'
foreach ($n in 1..3) {
  $body = @{ provider = 'ChatGPT'; model = 'GPT-5'; conversation_id = "p$n"; conversation_title = "Cuộc trò chuyện số $n"; prompt_content = "Viết giúp tôi đoạn giới thiệu số $n" } | ConvertTo-Json
  $utf8 = [System.Text.Encoding]::UTF8.GetBytes($body)
  try { Invoke-RestMethod -Method Post -Uri http://127.0.0.1:47821/api/ingest -ContentType 'application/json; charset=utf-8' -Body $utf8 -TimeoutSec 3 | Out-Null } catch { "ingest: $_" | Add-Content "$shots/run.log" }
}
Start-Sleep 3; Shot 'home-light'
Click 1600 546; Shot 'click-claude'      # Claude tile opens its page
Click 1518 411; Shot 'click-back'        # back button returns home
Close 'home-light'

foreach ($page in @(@('home', 'dark'), @('ChatGPT', 'light'), @('settings', 'light'), @('settings', 'dark'), @('history', 'light'), @('Grok', 'dark'))) {
  Open $page[0] $page[1]; Shot "$($page[0])-$($page[1])"; Close "$($page[0])-$($page[1])"
}

# Editing: popup is 752 tall, so the board starts at (1504, 328); cells are 99 x 92 apart.
Open 'edit' 'light'
Shot 'edit-light'
DragTo 1846 646 1648 738 'edit-drag-mid'            # AI Studio onto DeepSeek
Shot 'edit-drag-end'
DragTo 1684 402 1780 402 'edit-resize-mid'          # Claude: medium to long, by its corner
Shot 'edit-resize-end'
Click 1504 328; Shot 'edit-hide'                    # remove badge of the tile in the corner
Close 'edit-light'

Get-Content "$env:LOCALAPPDATA/UsageFollow/UsageFollow.log" -ErrorAction SilentlyContinue | Select-Object -Last 30 | Set-Content "$shots/app.log"
Remove-Item "$shots/preview.exe" -Force -ErrorAction SilentlyContinue
exit 0
