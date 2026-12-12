@echo off
setlocal
echo ==========================================================
echo   Building Usage Follow v2.7.5-beta-3 for Windows (WinUI 3 Rust)
echo ==========================================================

cd /d "%~dp0"
set "TARGET_DIR=%LOCALAPPDATA%\Temp\uf_winui3_target"

echo [*] Compiling Rust WinUI 3 release binary...
cargo build --release --target-dir "%TARGET_DIR%"
if errorlevel 1 (
    echo [!] Cargo build failed!
    pause
    exit /b 1
)

if not exist "dist" mkdir "dist"
if exist "dist\extension" rmdir /s /q "dist\extension"
mkdir "dist\extension"
if not exist "..\releases\v2.7.5-beta-3\windows" mkdir "..\releases\v2.7.5-beta-3\windows"
copy /Y "%TARGET_DIR%\release\UsageFollow.exe" "dist\UsageFollow.exe" >nul
copy /Y "%TARGET_DIR%\release\UsageFollow.exe" "..\releases\v2.7.5-beta-3\windows\UsageFollow.exe" >nul
xcopy /Y /E /I "..\extension\*" "dist\extension\" >nul
echo [+] Copied dist\UsageFollow.exe, dist\extension\, and ..\releases\v2.7.5-beta-3\windows\UsageFollow.exe

set "ISCC=%LOCALAPPDATA%\Programs\Inno Setup 6\ISCC.exe"
if not exist "%ISCC%" set "ISCC=C:\Program Files (x86)\Inno Setup 6\ISCC.exe"
if not exist "%ISCC%" set "ISCC=C:\Program Files\Inno Setup 6\ISCC.exe"

if exist "%ISCC%" (
    echo [*] Building Inno Setup installer...
    set "TEMP_ISS=%LOCALAPPDATA%\Temp\uf_iss_build"
    if exist "%TEMP_ISS%" rmdir /s /q "%TEMP_ISS%"
    mkdir "%TEMP_ISS%\dist\extension"
    copy /Y "setup.iss" "%TEMP_ISS%\setup.iss" >nul
    copy /Y "app_icon.ico" "%TEMP_ISS%\app_icon.ico" >nul
    copy /Y "dist\UsageFollow.exe" "%TEMP_ISS%\dist\UsageFollow.exe" >nul
    xcopy /Y /E /I "dist\extension\*" "%TEMP_ISS%\dist\extension\" >nul
    "%ISCC%" "%TEMP_ISS%\setup.iss"
    if not errorlevel 1 (
        copy /Y "%TEMP_ISS%\dist\UsageFollow_Setup_v2.7.5-beta-3.exe" "dist\UsageFollow_Setup_v2.7.5-beta-3.exe" >nul
        copy /Y "%TEMP_ISS%\dist\UsageFollow_Setup_v2.7.5-beta-3.exe" "..\releases\v2.7.5-beta-3\windows\UsageFollow_Setup_v2.7.5-beta-3.exe" >nul
        echo [+] Built dist\UsageFollow_Setup_v2.7.5-beta-3.exe and ..\releases\v2.7.5-beta-3\windows\UsageFollow_Setup_v2.7.5-beta-3.exe
    )
) else (
    echo [!] Inno Setup 6 not found. Skipping installer build.
)

echo.
echo Hoan tat!
pause
