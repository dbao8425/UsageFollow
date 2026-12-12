# Usage Follow v2.7.5-beta-3 cho Windows (Native WinUI 3 + Rust)

Phiên bản **v2.7.5-beta-3** viết thuần **Rust + WinUI 3** (`windows-reactor`), tích hợp **Dashboard Tổng quan** thống nhất khung **5 giờ & 7 ngày** cho cả **Claude**, **Antigravity** (Local + Cloud Mode OAuth), và **Gemini** (Companion Chrome/Edge Extension + Google One 5h/7d) cùng cơ sở dữ liệu SQLite cục bộ.

---

## Điểm nổi bật ở v2.7.5-beta-3

- **Dashboard Tổng quan (Overview)**:
  - Hàng 3 KPI Tile (`Claude`, `Antigravity`, `Gemini`) hiển thị trạng thái và phần trăm sử dụng 2 chữ số thập phân (`0.00%`).
  - Bảng so sánh thống nhất **Phiên 5 giờ & 7 ngày** cho cả 3 AI kèm thanh tiến trình và bộ đếm lượt / thời gian reset.
  - Thống kê SQLite 7 ngày: Top Models (`top_models_recent`) & phân bố Surface (`surface_breakdown_recent`: Desktop App / Web Browser / IDE).
- **Antigravity Cloud Mode (Dual-Fetch) + Antigravity 2.0 Desktop**:
  - Hỗ trợ song song phát hiện tiến trình cục bộ / Hook `usage_follow_bridge.ps1` và **Cloud Mode OAuth** (`cloudcode-pa.googleapis.com`, import 1-Click từ `gcloud auth print-access-token` hoặc dán Bearer token).
  - Hiển thị lượt sử dụng 5h / 7 ngày, `connection_mode`, hội thoại gần đây (`recent_conversations`), và quản lý nhiều tài khoản Antigravity.
- **Gemini Web Companion Extension (v2.7.5-beta-3) + Local Receiver**:
  - Local HTTP Receiver (`127.0.0.1:47821`) nhận dữ liệu trực tiếp từ Extension Chrome/Edge (`extension/`), hỗ trợ khung 5 giờ & 7 ngày cho từng tài khoản Google One cùng tùy chọn API Key.
- **Cơ sở dữ liệu SQLite (`usage_follow.db`) & tab Lịch sử**:
  - Lọc theo provider (`Tất cả`, `Claude`, `Antigravity`, `Gemini`), xuất CSV (`Xuất CSV`), mở thư mục DB (`Mở DB`), và xoá lịch sử (`Xoá`).

---

## Yêu cầu runtime
- Windows 10 / Windows 11 (ARM64 / x64) đã cài **Windows App Runtime** (mặc định có sẵn trên Windows 11 mới).

## Cách cài đặt & biên dịch
- Bộ cài đặt: `dist\UsageFollow_Setup_v2.7.5-beta-3.exe` (và `..\releases\v2.7.5-beta-3\windows\UsageFollow_Setup_v2.7.5-beta-3.exe`)
- File chạy trực tiếp (Portable): `dist\UsageFollow.exe` (và `..\releases\v2.7.5-beta-3\windows\UsageFollow.exe`)
- Biên dịch lại: chạy [`build.bat`](build.bat) hoặc `cargo build --release --target-dir "%LOCALAPPDATA%\Temp\uf_winui3_target"`.
