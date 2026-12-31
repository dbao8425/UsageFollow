# Runs the preview build once per page and captures the popup. Used by windows-preview.yml.
Add-Type -AssemblyName System.Drawing, System.Windows.Forms
$shots = Resolve-Path ../shots
try { Set-DisplayResolution -Width 1920 -Height 1080 -Force; Start-Sleep 2 } catch { "resolution: $_" }
(New-Object -ComObject Shell.Application).MinimizeAll()
$screen = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
"screen: $screen" | Tee-Object "$shots/run.log"

$pages = @(
  @('home', 'light'), @('home', 'dark'), @('edit', 'light'),
  @('Antigravity', 'light'), @('Claude', 'dark'), @('settings', 'light'), @('history', 'light')
)
foreach ($page in $pages) {
  $env:UF_PREVIEW = $page[0]
  $env:UF_THEME = $page[1]
  $name = "$($page[0])-$($page[1])"
  $app = Start-Process "$shots/preview.exe" -PassThru
  Start-Sleep 5
  foreach ($n in 1..2) {
    $body = @{ provider = 'ChatGPT'; model = 'GPT-5'; conversation_id = "p$n"; conversation_title = 'Build Web IELTS/HSK'; prompt_content = 'Build Web IELTS/HSK' } | ConvertTo-Json
    try { Invoke-RestMethod -Method Post -Uri http://127.0.0.1:47821/api/ingest -ContentType 'application/json' -Body $body -TimeoutSec 3 | Out-Null } catch { "ingest: $_" | Add-Content "$shots/run.log" }
  }
  Start-Sleep 4
  "$name running=$(-not $app.HasExited) exit=$($app.ExitCode)" | Tee-Object -Append "$shots/run.log"
  $image = New-Object System.Drawing.Bitmap $screen.Width, $screen.Height
  [System.Drawing.Graphics]::FromImage($image).CopyFromScreen($screen.Location, [System.Drawing.Point]::Empty, $screen.Size)
  $image.Save("$shots/$name.png")
  if (-not $app.HasExited) { Stop-Process $app -Force }
  Start-Sleep 1
}
Get-Content "$env:LOCALAPPDATA/UsageFollow/UsageFollow.log" -ErrorAction SilentlyContinue | Select-Object -Last 40 | Set-Content "$shots/app.log"
Get-WinEvent -FilterHashtable @{ LogName = 'Application'; Level = 2 } -MaxEvents 5 -ErrorAction SilentlyContinue | Format-List TimeCreated, Message | Out-String | Add-Content "$shots/app.log"
Remove-Item "$shots/preview.exe" -Force -ErrorAction SilentlyContinue
exit 0
