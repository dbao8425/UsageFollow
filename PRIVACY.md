# Usage Follow Privacy Policy

Last updated: 2026-12-31

Usage Follow is a desktop app with a companion browser extension. It shows how much of your AI service quotas you have used. The developer runs no server for it and receives no data from it: no analytics, no telemetry, no ads.

## What is stored on your computer

- Usage history: AI service, model, percentage used, time, conversation title and ID, project name (for coding tools, the name of the working folder), account label, device name, and up to the first 280 characters of a prompt. For messages that contain only files, their names are stored instead.
- Sign-in tokens and keys you add, in an encrypted local store.

The browser extension sends what it reads on supported AI websites only to the app on the same computer (`127.0.0.1:47821`).

## Google Drive sync (optional)

Sync is off until you sign in with Google. It then asks for two permissions:

- `drive.file`: create and use only the files that Usage Follow itself creates, in the `UsageFollow` folder of your own Google Drive. The app cannot see your other files.
- `userinfo.email`: show which account is connected.

The usage history above, including prompt excerpts, is saved to that folder so that your own devices can share it. Sign-in tokens and keys are never uploaded. Google user data is not sold, not shared with anyone else, not used for advertising, and not used to train AI models.

## Other connections

The app connects directly to the AI services you enable, to read your usage, and to GitHub, to check for and download updates. Their own privacy policies apply.

## Deleting your data

- Sign out in the app's settings, or remove access at <https://myaccount.google.com/permissions>.
- Delete the `UsageFollow` folder in your Google Drive to remove synced data.
- On macOS, delete `~/Library/Application Support/UsageFollow`. On Windows, delete `%LOCALAPPDATA%\UsageFollow`.

## Contact

Open an issue at <https://github.com/dbao8425/UsageFollow/issues>.

---

# Chính sách quyền riêng tư (tóm tắt tiếng Việt)

- Nhà phát triển không có máy chủ và không nhận bất kỳ dữ liệu nào của bạn.
- Lịch sử sử dụng (gồm tên cuộc trò chuyện, tên project hoặc thư mục làm việc, tối đa 280 ký tự đầu của prompt, và tên file nếu tin nhắn chỉ có file) lưu trên máy bạn. Token và khoá đăng nhập được mã hoá trên máy.
- Nếu bạn bật đồng bộ, lịch sử này được lưu vào thư mục `UsageFollow` trong Google Drive của chính bạn. App chỉ thấy các file do app tạo, không thấy file khác. Token và khoá không bao giờ được tải lên.
- Dữ liệu không bị bán, chia sẻ, dùng cho quảng cáo hay huấn luyện AI.
- Muốn xoá: đăng xuất trong app, xoá thư mục `UsageFollow` trên Drive và thư mục dữ liệu trên máy.
