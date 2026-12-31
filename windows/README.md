# Usage Follow v2.8.3 cho Windows (Native WinUI 3 + Rust)

Phiên bản **v2.8.3** viết thuần **Rust + WinUI 3** (`windows-reactor`), tích hợp **trang chính dạng thẻ** cho khung **5 giờ & 7 ngày** cho cả **Claude**, **Antigravity** (Local + Cloud Mode OAuth), và **Gemini** (Companion Chrome/Edge Extension + Google One 5h/7d) cùng cơ sở dữ liệu SQLite cục bộ.

---

## Điểm nổi bật ở v2.8.3

- **Trang chính dạng thẻ**: mỗi AI một thẻ có vòng hạn mức 5 giờ và 1 tuần; kéo để sắp xếp, kéo góc để đổi cỡ, ẩn và thêm thẻ.
- **Trang từng AI**: hạn mức, prompt gần nhất, tài khoản và kết nối.
- **Antigravity Cloud Mode (Dual-Fetch) + Antigravity 2.0 Desktop**:
  - Hỗ trợ song song phát hiện tiến trình cục bộ / Hook `usage_follow_bridge.ps1` và **Cloud Mode OAuth** (`cloudcode-pa.googleapis.com`, import 1-Click từ `gcloud auth print-access-token` hoặc dán Bearer token).
  - Hiển thị lượt sử dụng 5h / 7 ngày, `connection_mode`, hội thoại gần đây (`recent_conversations`), và quản lý nhiều tài khoản Antigravity.
- **Gemini Web Companion Extension (v2.8.3) + Local Receiver**:
  - Local HTTP Receiver (`127.0.0.1:47821`) nhận dữ liệu trực tiếp từ Extension Chrome/Edge (`extension/`), hỗ trợ khung 5 giờ & 7 ngày cho từng tài khoản Google One cùng tùy chọn API Key.
- **Cơ sở dữ liệu SQLite (`usage_follow.db`) & tab Lịch sử**:
  - Lọc theo provider (`Tất cả`, `Claude`, `Antigravity`, `Gemini`), xuất CSV (`Xuất CSV`), và xoá lịch sử (`Xoá lịch sử`, có hỏi lại); thư mục dữ liệu mở từ Cài đặt.

---

## Yêu cầu runtime
- Windows 10 / Windows 11 (ARM64 / x64) đã cài **Windows App Runtime** (mặc định có sẵn trên Windows 11 mới).

## Cách cài đặt & biên dịch
- Bộ cài đặt: `dist\UsageFollow_Setup_v2.8.3.exe` (và `..\releases\v2.8.3\windows\UsageFollow_Setup_v2.8.3.exe`)
- File chạy trực tiếp (Portable): `dist\UsageFollow.exe` (và `..\releases\v2.8.3\windows\UsageFollow.exe`)
- Biên dịch lại: chạy [`build.bat`](build.bat) hoặc `cargo build --release --target-dir "%LOCALAPPDATA%\Temp\uf_winui3_target"`.
