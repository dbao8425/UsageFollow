# Runs the preview build page by page, drives it with real mouse input and captures the popup.
# Used by windows-preview.yml.
Add-Type -AssemblyName System.Drawing, System.Windows.Forms, UIAutomationClient, UIAutomationTypes
Add-Type -Namespace Win -Name Mouse -MemberDefinition @'

[DllImport("user32.dll")] public static extern void mouse_event(uint flags, int dx, int dy, int data, System.UIntPtr extra);
[DllImport("user32.dll")] public static extern bool SystemParametersInfo(uint action, int param, System.IntPtr data, uint flags);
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
function Log($text) { $text | Tee-Object -Append "$shots/run.log" }
# Clicks a control by its accessible name, scrolling down to it when needed.
function ClickName($name) {
  $condition = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::NameProperty), $name
  $owner = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::ProcessIdProperty), $app.Id
  foreach ($try in 1..6) {
    $windows = [System.Windows.Automation.AutomationElement]::RootElement.FindAll('Children', $owner)
    foreach ($window in $windows) {
      # Buttons and lists first: a label or a whole expander can share the same name.
      $items = $window.FindAll('Descendants', $condition) | Sort-Object { @('ControlType.Button', 'ControlType.ComboBox', 'ControlType.ListItem').IndexOf($_.Current.ControlType.ProgrammaticName) -lt 0 }, { $_.Current.BoundingRectangle.Height }
      foreach ($item in $items) {
        $box = $item.Current.BoundingRectangle
        $bottom = $screen.Height - 70 # above the taskbar
        if (-not $item.Current.IsOffscreen -and $box.Width -gt 0 -and $box.Y + $box.Height / 2 -lt $bottom) {
          Click ([int]($box.X + $box.Width / 2)) ([int]($box.Y + $box.Height / 2)); return
        }
      }
    }
    Scroll -4
  }
  Log "NOT FOUND: $name"
}
function IsVisible($name) {
  $byName = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::NameProperty), $name
  $byApp = New-Object System.Windows.Automation.PropertyCondition ([System.Windows.Automation.AutomationElement]::ProcessIdProperty), $app.Id
  $both = New-Object System.Windows.Automation.AndCondition $byName, $byApp
  $item = [System.Windows.Automation.AutomationElement]::RootElement.FindFirst('Descendants', $both)
  [bool]($item -and -not $item.Current.IsOffscreen)
}
function Scroll([int]$notches) {
  MoveTo 1700 800
  [Win.Mouse]::mouse_event(0x0800, 0, 0, $notches * 120, [UIntPtr]::Zero); Start-Sleep -Milliseconds 700
}
$db = "$env:LOCALAPPDATA/UsageFollow/usage_follow.db"
function Sql($query) { python -c "import sqlite3,sys; c=sqlite3.connect(sys.argv[1],timeout=5); print(c.execute(sys.argv[2]).fetchall()); c.commit()" $db $query }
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

# Account sections with sample accounts, top and bottom of each page, then without any account.
$env:UF_ACCOUNTS = '1'
foreach ($page in 'Claude', 'Antigravity', 'Gemini', 'ChatGPT', 'AI Studio') {
  Open $page 'light'; Scroll -20; Shot "acc-$page"
  if ($page -eq 'Antigravity') { ClickName 'Hạn mức theo model'; Shot 'acc-Antigravity-open' }
  Close "acc-$page"
}
Open 'Claude' 'dark'; Scroll -20; Shot 'acc-Claude-dark'; Close 'acc-Claude-dark'
Remove-Item Env:UF_ACCOUNTS
Open 'Claude' 'light'; Shot 'empty-Claude'; Close 'empty-Claude'

# Expanders, switches and drop-downs must keep the user's choice after the page redraws.
$env:UF_ACCOUNTS = '1'
Open 'Claude' 'light'
ClickName 'Thêm tài khoản Claude'; Start-Sleep 3; Scroll -20; Shot 'expander-open'
Log "expander open: $(IsVisible 'Lấy từ Claude Desktop')"
ClickName 'Thêm tài khoản Claude'; Start-Sleep 3
Log "expander closed: $(-not (IsVisible 'Lấy từ Claude Desktop'))"
Close 'expander'
Remove-Item Env:UF_ACCOUNTS
Open 'settings' 'light'
ClickName 'Đồng bộ nội dung prompt'; Start-Sleep 3
Log "prompt switch off: $(Sql "select value from sync_state where key='sync_prompts'")"
ClickName 'Đồng bộ nội dung prompt'; Start-Sleep 3
Log "prompt switch on: $(Sql "select value from sync_state where key='sync_prompts'")"
ClickName 'Giao diện'; ClickName 'Tối'; Start-Sleep 3; Shot 'theme-picked'
Close 'choices'

# Deleting history asks first. One old event is added so that a shorter retention has something to delete.
Log "old event: $(Sql "insert into usage_events(event_uid,timestamp,time_display,provider,account_id,account_label,surface,model,effort,scope,old_percent,new_percent,delta_percent,remaining_percent) values('old1','2026-06-01T00:00:00+00:00','01/06','Claude','a','a','Web','Opus','High','Prompt',0,0,0,100)")"
$count = "select count(*) from usage_events"
Open 'settings' 'light'
Log "start: $(Sql $count)"
ClickName 'Giữ lịch sử trên máy'; ClickName '90 ngày'; Shot 'ask-retention'
Log "asked: $(Sql $count)"
ClickName 'Huỷ'; Log "cancelled: $(Sql $count) $(Sql "select value from sync_state where key='sync_retention'")"
ClickName 'Giữ lịch sử trên máy'; ClickName '90 ngày'; ClickName 'Xoá'; Shot 'ask-retention-done'
Log "confirmed: $(Sql $count) $(Sql "select value from sync_state where key='sync_retention'")"
Close 'ask-retention'
Open 'history' 'light'
ClickName 'Xoá lịch sử'; Shot 'ask-history'; ClickName 'Huỷ'; Log "history cancelled: $(Sql $count)"
ClickName 'Xoá lịch sử'; ClickName 'Xoá'; Shot 'ask-history-done'; Log "history confirmed: $(Sql $count)"
Close 'ask-history'

# Display scale 125% and 150% (steps above the recommended scale).
$env:UF_ACCOUNTS = '1'
foreach ($step in 1, 2) {
  $percent = 100 + 25 * $step
  [Win.Mouse]::SystemParametersInfo(0x9F, $step, [IntPtr]::Zero, 1) | Out-Null; Start-Sleep 4
  foreach ($page in 'home', 'edit', 'settings', 'Claude') { Open $page 'light'; Shot "dpi$percent-$page"; Close "dpi$percent-$page" }
}
[Win.Mouse]::SystemParametersInfo(0x9F, 0, [IntPtr]::Zero, 1) | Out-Null; Start-Sleep 4
Remove-Item Env:UF_ACCOUNTS

# Installer: install silently, start the installed app, check it answers, uninstall.
$setup = Get-ChildItem dist/UsageFollow_Setup_preview.exe -ErrorAction SilentlyContinue
if ($setup) {
  $install = Start-Process $setup.FullName -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/CURRENTUSER' -PassThru -Wait
  $exe = "$env:LOCALAPPDATA/Programs/UsageFollow/UsageFollow.exe"
  Log "installer exit=$($install.ExitCode) installed=$(Test-Path $exe) extension=$(Test-Path "$env:LOCALAPPDATA/Programs/UsageFollow/extension/manifest.json")"
  if (Test-Path $exe) {
    Get-Process UsageFollow -ErrorAction SilentlyContinue | Stop-Process -Force
    $app = Start-Process $exe -PassThru; Start-Sleep 8
    try { Log "health: $((Invoke-WebRequest http://127.0.0.1:47821/api/health -TimeoutSec 3).Content)" } catch { Log "health: $_" }
    Shot 'installed'; Close 'installed'
    $remove = Start-Process "$env:LOCALAPPDATA/Programs/UsageFollow/unins000.exe" -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES' -PassThru -Wait
    Start-Sleep 3; Log "uninstall exit=$($remove.ExitCode) left=$(Test-Path $exe)"
  }
} else { Log 'no installer' }

Get-Content "$env:LOCALAPPDATA/UsageFollow/UsageFollow.log" -ErrorAction SilentlyContinue | Select-Object -Last 30 | Set-Content "$shots/app.log"
Remove-Item "$shots/preview.exe" -Force -ErrorAction SilentlyContinue
exit 0
