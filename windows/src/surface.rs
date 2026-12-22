//! Event-driven Surface Detector (Windows).
//! Called on-demand ONLY when a usage delta is detected — zero background polling thread.

use windows_sys::Win32::Foundation::CloseHandle;
use windows_sys::Win32::System::Diagnostics::ToolHelp::{
    CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W, TH32CS_SNAPPROCESS,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    GetForegroundWindow, GetWindowTextW, GetWindowThreadProcessId,
};

fn process_name_from_pid(target_pid: u32) -> Option<String> {
    if target_pid == 0 {
        return None;
    }
    unsafe {
        let snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if snap == -1isize as _ || snap.is_null() {
            return None;
        }
        let mut entry: PROCESSENTRY32W = std::mem::zeroed();
        entry.dwSize = std::mem::size_of::<PROCESSENTRY32W>() as u32;
        let mut found = None;
        if Process32FirstW(snap, &mut entry) != 0 {
            loop {
                if entry.th32ProcessID == target_pid {
                    let len = entry
                        .szExeFile
                        .iter()
                        .position(|&c| c == 0)
                        .unwrap_or(entry.szExeFile.len());
                    found = Some(String::from_utf16_lossy(&entry.szExeFile[..len]));
                    break;
                }
                if Process32NextW(snap, &mut entry) == 0 {
                    break;
                }
            }
        }
        CloseHandle(snap);
        found
    }
}

/// Detects whether the user is currently using Desktop App, Web Browser, or IDE/CLI.
pub fn detect_surface(provider: &str) -> String {
    unsafe {
        let hwnd = GetForegroundWindow();
        if hwnd.is_null() {
            return default_surface(provider);
        }

        let mut pid: u32 = 0;
        GetWindowThreadProcessId(hwnd, &mut pid);

        let mut title_buf = [0u16; 256];
        let title_len = GetWindowTextW(hwnd, title_buf.as_mut_ptr(), title_buf.len() as i32);
        let title = if title_len > 0 {
            String::from_utf16_lossy(&title_buf[..title_len as usize])
        } else {
            String::new()
        };
        let title_lower = title.to_lowercase();

        let proc_name = process_name_from_pid(pid).unwrap_or_default();
        let proc_lower = proc_name.to_lowercase();

        if proc_lower.contains("claude") {
            return "Desktop App (Claude)".to_string();
        }
        let office_suffix = if provider == "Claude" { " (Claude)" } else { "" };
        if proc_lower.contains("winword") {
            return format!("MS Word{office_suffix}");
        }
        if proc_lower.contains("excel") {
            return format!("MS Excel{office_suffix}");
        }
        if proc_lower.contains("powerpnt") {
            return format!("MS PowerPoint{office_suffix}");
        }
        if proc_lower.contains("outlook") || proc_lower == "olk.exe" || proc_lower == "olk" {
            return format!("MS Outlook{office_suffix}");
        }
        if proc_lower.contains("antigravity") || proc_lower.contains("agy") {
            return "Desktop App (Antigravity)".to_string();
        }
        if proc_lower.contains("code") || proc_lower.contains("cursor") || proc_lower.contains("windsurf") {
            return "IDE (Antigravity)".to_string();
        }
        if proc_lower.contains("windowsterminal")
            || proc_lower.contains("powershell")
            || proc_lower.contains("cmd")
            || proc_lower.contains("wt.exe")
        {
            return "CLI / Terminal".to_string();
        }

        let browser = if proc_lower.contains("chrome") {
            Some("Chrome")
        } else if proc_lower.contains("msedge") {
            Some("Edge")
        } else if proc_lower.contains("brave") {
            Some("Brave")
        } else if proc_lower.contains("arc") {
            Some("Arc")
        } else if proc_lower.contains("firefox") {
            Some("Firefox")
        } else if proc_lower.contains("opera") {
            Some("Opera")
        } else if proc_lower.contains("vivaldi") {
            Some("Vivaldi")
        } else {
            None
        };

        if let Some(b) = browser {
            if title_lower.contains("claude") || provider == "Claude" {
                return format!("Web ({b})");
            }
            if title_lower.contains("gemini") || provider == "Gemini" {
                return format!("Web ({b})");
            }
            return format!("Web ({b})");
        }

        default_surface(provider)
    }
}

fn default_surface(provider: &str) -> String {
    match provider {
        "Claude" => "Claude (Web/Desktop)".to_string(),
        "Antigravity" => "Antigravity IDE/App".to_string(),
        "Gemini" => "Gemini (Web/API)".to_string(),
        "AI Studio" => "Google AI Studio (Web/API)".to_string(),
        _ => "Unknown".to_string(),
    }
}
