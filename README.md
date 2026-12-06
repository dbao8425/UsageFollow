# Usage Follow (v2.7.5-beta-1)

**Usage Follow** là ứng dụng theo dõi hạn mức sử dụng AI đa nền tảng (**Windows** & **macOS**) cho **Claude**, **Antigravity**, **Gemini** và **ChatGPT** với thiết kế native, độ chính xác **2 chữ số thập phân (`0.00%`)**, lưu trữ **SQLite**, **đồng bộ đa thiết bị qua Google Drive**, **tự động cập nhật 0-click** và **thông báo cảnh báo hạn mức gốc của hệ điều hành**.

> **Usage Follow** is a native cross-platform AI quota & usage monitor for **Windows** and **macOS**, tracking **Claude**, **Antigravity**, **Gemini**, and **ChatGPT** across **separate quota pools** with **2-decimal precision (`0.00%`)**, local **SQLite** history, **Google Drive cross-device sync**, **0-click auto-updater (App + Extension)**, and **native 80%/95%/Reset notifications**.

---

## Tính năng chính / Key Features

### 1. Tách biệt Pool hạn mức theo nhà cung cấp (Separate Quota Pools)
- **Claude**:
  - Hỗ trợ **nhiều tài khoản (multi-account)** với nhãn tùy chỉnh, bật/tắt hoặc xoá từng tài khoản.
  - Đồng bộ 1-Click từ **Claude Desktop** / **Trình duyệt (Chrome/Edge/Brave/Safari)** hoặc nhập `sessionKey` thủ công.
  - Theo dõi các cửa sổ hạn mức: Phiên 5 giờ (5h Session), Hàng tuần (Weekly), Opus, Sonnet.
  - Khi phát sinh mức tiêu thụ (`delta >= 0.05%`), tự động lấy thông tin **model + version**, **effort**, **conversation_id / title**, và **prompt** gần nhất.
- **Antigravity**:
  - **Cloud Mode (Dual-Fetch via `cloudcode-pa.googleapis.com`)**: Hỗ trợ kết nối đa tài khoản qua Google OAuth Bearer Token hoặc import 1-Click từ `gcloud auth print-access-token` (`loadCodeAssist` & `fetchAvailableModels`), kết hợp song song với Local `language_server` / Port + CSRF Token thủ công.
  - Hỗ trợ **Antigravity 2.0 Desktop** với dual CSRF headers (`X-Codeium-Csrf-Token` / `X-Antigravity-Csrf-Token`), fallback `ConversationService/ListConversations`, cài đặt **1-click hook** (`~/.gemini/antigravity/usage_follow_bridge.ps1`), thống kê số lượt **5h / 7d**, **Prompt Credits**, hạn mức từng model kèm nhãn **Effort** và hội thoại gần đây.
- **Gemini** *(Pool tách biệt hoàn toàn với Antigravity)*:
  - Quản lý **nhiều tài khoản Gemini** độc lập với Antigravity, hiển thị thanh tiến trình thống nhất **Phiên 5 giờ (`5h`)** và **Hàng tuần (`7d`)** kèm đồng hồ đếm ngược reset, số lượt prompt `5h / 7d`, model gần nhất, effort và cảnh báo giới hạn.
  - **Chrome/Edge Companion Bridge (`extension/` v2.7.5-beta-1)**: Tự động lấy `%` thực tế từ `gemini.google.com/usage` (quét ngầm + hỗ trợ đa tài khoản `/u/N/usage`), hiển thị **Floating Mini-Overlay** kéo-thả trực tiếp trên trang Gemini (tự thích ứng Light/Dark), đồng bộ về Local Receiver (`127.0.0.1:47821`) và **tự nạp lại 0-click (`chrome.runtime.reload()`)** khi app cập nhật bản mới.
  - Hỗ trợ kiểm tra model qua **Gemini API Key** (tùy chọn).
- **ChatGPT**:
  - Theo dõi hạn mức tài khoản ChatGPT song song cùng Claude, Antigravity và Gemini, ghi nhận lịch sử tiêu thụ và bắn cảnh báo ngưỡng hạn mức.

### 2. Đồng bộ Đa Thiết Bị, Tự Động Cập Nhật & Thông Báo Hệ Thống
- **Google Drive Cross-Device Sync (`My Drive/UsageFollow/`)**:
  - Liên thông lịch sử giữa **macOS** và **Windows** qua delta `.jsonl` (tự nén `.jsonl.gz` tháng cũ) bằng Google OAuth loopback (PKCE, scope `drive.file`), Push tức thì (~2s) + Pull siêu nhẹ qua Drive `changes.list` & HTTP `Range`. Tuyệt đối không đồng bộ `sessionKey` hay OAuth token lên cloud.
  - Hiển thị danh sách thiết bị đang liên thông, badge thiết bị trong tab Lịch sử kèm bộ lọc **Tất cả máy / Chỉ máy này**, công tắc đồng bộ prompt và tuỳ chọn thời gian lưu trữ (`90 ngày / 1 năm / Tất cả`).
- **0-Click In-App Auto-Updater (App + Extension)**:
  - Tự động kiểm tra `update-manifest.json` từ GitHub Releases (`Stable` / `Beta`), xác thực **SHA-256**, tự cập nhật ứng dụng (macOS `.app` có rollback `.bak`; Windows Inno Setup silent hoặc Portable swap) và tự giải nén + reload Chrome/Edge Extension không cần thao tác tay.
- **Thông báo gốc của Hệ điều hành (80% / 95% / Reset)**:
  - Cảnh báo qua `UNUserNotificationCenter` (macOS) / Windows Toast Notification khi bất kỳ AI nào đạt **≥ 80%**, **≥ 95%**, hoặc **vừa Reset** (chống spam theo từng chu kỳ reset, bật/tắt được trong Cài đặt).

### 3. Nền tảng Native & Kiến trúc lưu trữ
- **Windows (`windows/`)**:
  - Viết bằng **Rust + Native WinUI 3 (`windows-reactor 0.101`)** với hiệu ứng **Mica** (không dùng WebView2).
  - Lưu trữ lịch sử bằng **SQLite (`rusqlite` bundled)** tại `%LOCALAPPDATA%\UsageFollow\usage_follow.db`; thông tin nhạy cảm (`sessionKey`, API key, CSRF token) được mã hóa bằng **Windows DPAPI**.
  - Nhận diện ứng dụng/surface đang dùng theo sự kiện Win32 (`surface.rs`), đóng gói portable `.exe` và bộ cài đặt **Inno Setup**.
- **macOS (`macos/`)**:
  - Viết bằng **Swift / SwiftUI** dạng ứng dụng menu bar (`LSUIElement`), hỗ trợ **Native Apple Liquid Glass** (`GlassEffectContainer`, `.glassEffect`, `.glassEffectID`, `.buttonStyle(.glass)` trên macOS 26+ với fallback `.regularMaterial` cho macOS 13+).
  - Lưu trữ lịch sử bằng **SQLite3** tại `~/Library/Application Support/UsageFollow/usage_follow.db`; thông tin nhạy cảm lưu trong **macOS Keychain**.
  - Nhận diện surface theo sự kiện bằng `NSWorkspace.shared.frontmostApplication` (`SurfaceDetector.swift`), không polling nền.

### 4. Dashboard Tổng quan & Lịch sử (Dashboard & History)
- **Dashboard `Tổng quan` thiết kế mới**:
  - Hàng **3 KPI Tiles** so sánh nhanh **Claude**, **Antigravity**, và **Gemini** (`XX.XX%`, số lượt `5h / 7d`, trạng thái kết nối).
  - Bảng so sánh thống nhất **Phiên 5 giờ & 7 ngày** cho cả 3 nhà cung cấp kèm thanh tiến trình và bộ đếm thời gian reset.
  - Thống kê **SQLite 7 ngày gần nhất**: Top Models (`top_models_recent`) và phân bổ Surface (`surface_breakdown_recent`: Desktop App vs Web Browser vs IDE), kèm 5 hoạt động gần nhất.
- 5 tab trực quan: `Tổng quan`, `Claude`, `Antigravity`, `Gemini`, `Lịch sử`.
- Độ chính xác hiển thị **2 chữ số thập phân** (`{:.2}%`, `{:+.2}%`) thống nhất trên toàn bộ UI và database.
- Lọc lịch sử theo nhà cung cấp (`Tất cả`, `Claude`, `Antigravity`, `Gemini`), hiển thị chi tiết thời gian, tài khoản, surface, model + effort, biến động phần trăm, tiêu đề hội thoại và nội dung prompt.
- Xuất CSV (`usage_export_*.csv`) và mở nhanh thư mục chứa SQLite DB.

---

## Cấu trúc thư mục / Repository Structure

```text
.
├── extension/               # Chrome/Edge MV3 Companion Bridge cho Gemini Web (127.0.0.1:47821)
├── windows/                 # Mã nguồn Rust + WinUI 3 & script build Windows
├── macos/                   # Mã nguồn SwiftPM + SwiftUI (Liquid Glass) & script build macOS
├── releases/                # Lưu trữ các bản phát hành theo từng phiên bản
│   ├── v1.0.0/              # ClaudeUsage v1.0.0 (Windows & macOS)
│   ├── v2.0.0/              # Usage Follow v2.0.0 (Windows & macOS)
│   ├── v2.5.0/              # Usage Follow v2.5.0 / v2.5.1 (Windows & macOS)
│   ├── v2.6.0/              # Usage Follow v2.6.0 (Windows, macOS & Chrome/Edge Extension)
│   ├── v2.7.0/              # Usage Follow v2.7.0 (Cross-Device Sync, Auto-Updater, Notifications)
│   ├── v2.7.4/              # Usage Follow v2.7.4 (Windows & macOS, Extension)
│   └── v2.7.5-beta-1/       # Usage Follow v2.7.5-beta-1 (bản mới nhất)
├── README.md
└── CHANGELOG.md
```

---

## Build nhanh / Quick Build

### Windows
Yêu cầu Rust toolchain, Windows App Runtime (có sẵn trên Windows 11), và Inno Setup 6 (nếu tạo bộ cài):
```powershell
cd windows
.\build.bat
```

### Chrome / Edge Extension (`extension/`) — Gemini Usage Monitor & Auto-Tracking
1. Mở `chrome://extensions` (hoặc `edge://extensions`) và bật **Developer mode**.
2. Chọn **Load unpacked** -> trỏ tới thư mục extension cố định (mở nhanh bằng nút **"Mở thư mục Extension"** trong tab Gemini của app, hoặc `releases/v2.7.5-beta-1/extension/`).
   - Extension tự động quét ngầm `%` thực tế từ `gemini.google.com/usage`, hiển thị **Floating Mini-Overlay** kéo-thả trên `gemini.google.com`, đồng bộ về `http://127.0.0.1:47821` và tự reload 0-click khi app cập nhật bản mới.

### macOS
Yêu cầu Xcode / Swift 5.9+ (Swift 6.2+ để kích hoạt đầy đủ Liquid Glass API trên macOS 26):
```zsh
cd macos
./build.sh
open UsageFollow.app
```
