# Changelog

All notable changes to **Usage Follow** (formerly **ClaudeUsage**) are documented in this file.

---

## [2.8.4] - 2027-01-01

### Added
- **Quản lý tài khoản trên macOS**: trang chi tiết của **Claude**, **Antigravity**, và **Gemini** có danh sách tài khoản đã kết nối kèm công tắc bật/tắt và nút xoá từng tài khoản; tự phân biệt tài khoản trùng tên bằng email / mã `org`.
- **Hiển thị tài khoản trên lịch sử & 5 prompt gần nhất (macOS)**: mỗi dòng lịch sử ghi rõ tài khoản (email hoặc nhãn) ở đầu dòng chú thích; đổi tài khoản trong `Picker` của Claude/Gemini sẽ lọc luôn danh sách 5 prompt gần nhất theo đúng tài khoản đó.
- **Theo dõi lượt dùng & ước tính `~%` cho gói Claude Free (macOS)**: khi API `/usage` không công bố `%` (gói Free), app tự bắt lượt prompt mới từ `chat_conversations` (tên chat, project, prompt, model) và hiển thị ước tính `~4%/lượt` trong 5 giờ thay vì kẹt ở `"Đang đồng bộ"`.

### Changed
- **Tối ưu RAM & CPU cho Browser Extension (Dia/Chrome)**:
  - Ngắt ngay `MutationObserver` & `pollTimer` và đặt `about:blank` trước khi gỡ iframe ẩn `/usage` để giải phóng bộ nhớ Angular ngay lập tức; giãn chu kỳ sync nền lên 15 phút và chỉ dùng `offscreen` khi có prompt mới hoặc bấm Đồng bộ.
  - Giãn chu kỳ vẽ lại widget nổi Gemini từ 2 giây lên 30 giây (chỉ chạy khi tab đang hiển thị).
  - Giãn `HEARTBEAT_ALARM` lên 5 phút, `sendHeartbeat` lên 3 phút, AI Studio lên 30 giây và `conversation_meta` lên 10 giây.
- **Tối ưu đọc log Claude Code & Antigravity (macOS)**: thêm cache theo `(path, mtime, fileSize)` cho `ClaudeCodeLogReader.readLocalSummary()` (giảm từ ~3 giây xuống ~2 ms khi refresh), chỉ đọc phần đuôi file log lớn và đẩy toàn bộ việc đọc log ra khỏi Main Thread.

### Fixed
- **Treo cứng (Not Responding) trên macOS khi sang tháng mới**: sửa lỗi pipe deadlock 64 KB trong `SyncService.runFilterProcess` khi nén/giải nén `gzip`/`gunzip` file đồng bộ lớn trên Main Thread (chuyển sang ghi `stdin` song song đọc `stdout` trên background task).
- **Tương phản kém ở chế độ Sáng (macOS)**: ép `NSAppearance.darkAqua` cho `FloatingControlCenterPanel` (giữ `SoftBackdropView` đọc `NSApp.effectiveAppearance`) để các nút `Picker`, menu thả xuống và control AppKit hiển thị nền tối chữ trắng rõ nét.
- **Trùng tài khoản Claude & kẹt phiên đăng nhập (macOS)**: xoá sạch cookie cũ trong `LoginWindow` mỗi lần mở `Đăng nhập Claude`, lấy lại email cho tài khoản đã có `org_id`, và tự cập nhật key vào tài khoản sẵn có khi trùng `sessionKey` / `org_id`.
- **Nhận nhầm tên gói Gemini**: chỉ đọc `.mavatar-tier-label` ở góc dưới sidebar (từ cả tab Gemini chính lẫn `/usage`) và lưu bền vào `sync_state`, tránh bắt nhầm badge `PRO` cạnh tiêu đề "Hạn mức sử dụng" trên tài khoản Plus.

---

## [2.8.3] - 2026-12-31

### Added
- **Logo mới** cho ứng dụng macOS và Windows. Windows tự thay icon cũ ở khay hệ thống khi mở bản mới.
- **Cài đặt macOS**: công tắc `Đồng bộ nội dung prompt` và lựa chọn `Giữ lịch sử trên máy` (90 ngày / 1 năm / Tất cả). App hỏi lại trước khi xoá các lượt cũ.
- **Tên project** trong lịch sử (macOS & Windows): Claude, ChatGPT, Gemini (sổ ghi chú), Perplexity, Grok, Qwen; với Claude Code (macOS) và Antigravity là thư mục làm việc.
- **Hạn mức thật của Grok và Poe**, số lượt còn lại của Perplexity, đọc từ chính trang web qua extension.
- **Tên gói đăng ký** của Claude, ChatGPT và Gemini.

### Changed
- AI không công bố hạn mức (DeepSeek, Qwen) hiện mức ước tính dạng `~12%` kèm số lượt, không còn cảnh báo màu cam theo số ước tính và không ghi số ước tính vào lịch sử.
- **Tài khoản và kết nối (Windows)** sắp xếp lại: mỗi tài khoản một thẻ có công tắc theo dõi và nút xoá, không lặp lại hạn mức đã có ở đầu trang, phần ít dùng nằm trong khung thu gọn.
- **Bảng chi tiết (macOS)** dùng cùng màu và ngưỡng cảnh báo `80%` / `95%` với các thẻ.

### Fixed
- **Khung thu gọn trên Windows** mở ra rồi tự đóng lại ngay.
- **Thứ tự lịch sử giữa hai máy (macOS & Windows)**: lượt ghi trên Windows bị xếp lệch theo múi giờ (7 giờ ở Việt Nam) và số lượt 5 giờ / 7 ngày có thể đếm sai. Các lượt cũ được sửa một lần khi mở app.
- Trang chính trên Windows còn hàng trống nếu đóng app khi đang chỉnh sửa thẻ.
- **Gói chỉ có một hạn mức** (ví dụ chỉ có tuần hoặc chỉ có ngày) không còn hiện "Chưa đăng nhập" hay dòng "Phiên 5 giờ 0%"; hạn mức mà gói không còn thì được bỏ đi.
- **Tên cuộc trò chuyện mới trên web** được thay bằng tên thật thay vì giữ nguyên câu prompt; đổi tên hoặc chuyển project sau đó cũng được cập nhật và đồng bộ sang máy khác.
- **Prompt của Claude Code (macOS)** không còn bị thay bằng dòng kỹ thuật như `[Image: ...]`; các lượt cũ được khôi phục từ log còn trên máy.
- Tin nhắn Claude chỉ có file hiện `[Gửi file: tên file]` thay vì để trống.
- Một prompt trên Perplexity bị ghi thành hai lượt.

---

## [2.8.2] - 2026-12-31

### Added
- **Cỡ thẻ `1×3` và `1×4` cho mọi thẻ AI (macOS)**: AI có một nhóm hạn mức (Claude, ChatGPT, Gemini, AI Studio...) chuyển sang thanh thẳng khi dài hơn 2 ô; Antigravity vẫn dùng vòng tròn, mỗi nhóm (Gemini, Claude & GPT) một vòng.
- **Lưới Control Center có toạ độ (`TileGrid.swift`)**: đặt thẻ vào ô bất kỳ và chừa ô trống; khi kéo hoặc đổi cỡ, các thẻ khác tự dạt ra theo thời gian thực. Bố cục đã lưu được chuyển sang tự động. Thẻ Hoạt động đổi được `2×2` ↔ `1×4`, hàng nút nhanh di chuyển được.
- **Chỉnh sửa thẻ (Windows)**: kéo để di chuyển, kéo góc để đổi cỡ, ẩn và thêm thẻ; bố cục được lưu trên máy.

### Changed
- **Giao diện sát Control Center hơn (macOS)**: kính xám với chữ trắng ở cả chế độ sáng và tối, lớp mờ phía sau nhoè dần từ mép, bảng chi tiết trong hơn và tự co theo nội dung.
- **Hiệu ứng mở/đóng thẻ**: thẻ biến hình liên tục thành bảng rồi thu về đúng vị trí, không còn nảy; tôn trọng cài đặt "Giảm chuyển động".
- **Thanh thông tin** bố cục lại theo kiểu Display/Sound, hiện tiến độ khi tải bản cập nhật và kết quả kiểm tra cập nhật.
- **Popup Browser Extension** rút gọn còn một màn hình trạng thái đồng bộ: kết nối, lần gửi gần nhất của từng AI, lỗi gửi và yêu cầu tải lại. Xem quota là việc của ứng dụng.
- **Giao diện Windows mới**: trang chính dạng thẻ với vòng hạn mức như macOS, Antigravity hiện cả hai nhóm Gemini và Claude & GPT, thẻ từ 80% có viền cảnh báo. Mỗi AI có trang riêng gồm hạn mức và prompt gần nhất.
- **Cài đặt và Lịch sử (Windows)** gọn hơn; app hỏi lại trước khi xoá lịch sử hoặc rút ngắn thời gian lưu.

### Fixed
- Chữ bị cắt trên thẻ `1×2` và `% tăng` bị xuống dòng trên thẻ Hoạt động.
- Góc kéo đổi cỡ bị chìm màu trong chế độ `Edit Controls`.
- Logo ChatGPT màu đen bị chìm trong popup extension ở chế độ tối.
- **Đồng bộ Google Drive (macOS & Windows)**: khi Google kết thúc phiên đăng nhập, app hiện `Cần đăng nhập lại` và nút `Đăng nhập lại Google` thay vì vẫn báo `Đã kết nối` và ẩn nút đăng nhập. Các lượt chưa đồng bộ được giữ lại và đẩy lên sau khi đăng nhập.

---

## [2.8.1] - 2026-12-23

### Changed
- Nâng số phiên bản lên **`v2.8.1`** (macOS, Windows & Browser Extension) để các máy đang chạy bản thử `v2.8.0` nhận tự động cập nhật (Auto-Updater) với toàn bộ bản hoàn thiện UX Control Center Liquid Glass, AI Studio Free Tier và giao diện Extension mới.

---

## [2.8.0] - 2026-12-23

### Added
- **Giao diện macOS 26 Control Center Liquid Glass không viền (`ControlCenterPanel.swift`)**:
  - Thay `NSPopover` bằng `NSPanel` trong suốt không viền với hiệu ứng kính `.glassEffect(.regular)` thuần, vùng đệm bóng mờ không cắt viền (`scrollClipDisabled`), hàng tiêu đề **`1×4`** trên cùng (`Usage Follow`, `Cập nhật`, `Extension`), lưới 4 cột chuẩn từng pixel theo đơn vị ô tròn (`68×68` / `146×68` / `146×146`), 2 vòng đồng tâm quanh logo (vòng trong **5h/RPD** nhạt hơn, vòng ngoài **1 tuần** đậm hơn), phóng mượt từ từng thẻ (`matchedGeometryEffect`), và chế độ **`Edit Controls`** hỗ trợ ẩn/hiện (`−`/`+`), kéo-thả sắp xếp vị trí và kéo cung góc resize real-time.
  - **Thẻ Hoạt động (`2×2`)** thiết kế lại với biểu đồ 7 ngày thật từ SQLite (`T2..CN`), tổng lượt hôm nay, cuộc trò chuyện mới nhất kèm logo/% delta/thời gian tương đối và Top AI hôm nay.
  - **Panel chi tiết chuẩn Apple HIG**: sub-card đóng vùng từng nhóm model, phân cấp tiêu đề đậm rõ, đồng nhất tiếng Việt (`Phiên 5 giờ` / `Hạn mức 1 tuần`), thanh tiến độ mảnh không nhiễu số lặp, và tự gộp cặp bản ghi `5h`+`1w` trùng trong 5 prompt gần nhất.
- **Theo dõi thêm 5 AI nền Web qua Extension (`content_web_ai.js` + `WebAiService.swift` + Windows `ingest_server.rs`)**:
  - Hỗ trợ **Perplexity**, **Grok**, **Poe**, **DeepSeek**, **Qwen** (tự bắt prompt, tên cuộc trò chuyện, model, điểm/hạn mức hiển thị & cảnh báo chạm limit; bật nhanh bằng nút `+` trong `Edit Controls`).
- **Theo dõi riêng Google AI Studio (macOS, Windows & Extension v2.8.0)**:
  - **Web Extension (`content_aistudio.js`)**: tự động bắt prompt, tên cuộc trò chuyện, model và bảng Rate Limits / Usage trên `aistudio.google.com/usage` về provider độc lập **`AI Studio`**.
  - **Google Cloud Monitoring OAuth (`AiStudioService.swift` / `aistudio_service.rs`)**: gửi kèm `X-Goog-User-Project` theo đúng project người dùng, mở link kèm `authuser=<email>`, và tự động chuyển êm sang chế độ **Free Tier (Extension)** nếu project chưa bật Billing.
  - Cập nhật popup Browser Extension hỗ trợ đầy đủ 9 AI (kèm bộ icon trong `extension/icons/providers/`).
- **Nhận diện plugin Claude trong Microsoft Office (macOS & Windows)**:
  - `SurfaceDetector` tự động gắn nhãn nguồn `MS Word (Claude)`, `MS Excel (Claude)`, `MS PowerPoint (Claude)`, `MS Outlook (Claude)` khi quota Claude thay đổi trong lúc làm việc với bộ ứng dụng Office.

### Fixed
- **Đồng bộ tên cuộc trò chuyện khi đổi tên & Backfill DB (macOS & Windows)**:
  - Ưu tiên đọc tiêu đề người dùng chỉnh sửa từ `~/.gemini/antigravity/annotations/<conv_id>.pbtxt` trước `conversation_summaries.db`, không còn để cache `lastHookTitle` đè tên mới trong 5 phút.
  - Thêm `syncConversationTitle` (`UPDATE usage_events`) để tự động cập nhật lại tên mới cho toàn bộ dòng cũ cùng `conversation_id` (và tự backfill các dòng cũ bị dính tên tạm/prompt như `'1'` khi khởi động app).
  - Chỉ đọc `<USER_REQUEST>` từ các bước `type == "USER_INPUT"` / `source in (USER, USER_EXPLICIT)` trong `transcript.jsonl`, tránh bắt nhầm nội dung tool output chứa thẻ `<USER_REQUEST>`.

---

## [2.7.6] - 2026-12-19

### Added
- **Claude Effort Detection (macOS & Windows)**:
  - Đọc chính xác mức `effort` (`Low` / `Medium` / `High` / `Max` / `Extra High` / `Minimal` / `Extended Thinking` / `Standard`) từ cả **Claude Code** (`perTurnEffort` / `effort` / `~/.claude/settings.json`) và **Claude Web** (`settings.effort_level` / `reasoning_effort` / `paprika_mode` / thinking blocks).
- **Antigravity Independent Menu Bar Tracking (macOS)**:
  - Theo dõi độc lập 2 nhóm quota **Gemini Models** (`Gemini 5h/1w`) và **Claude and GPT models** (`Claude 5h/1w`) trên thanh menu bar để nhóm này không che khuất biến động của nhóm kia.

### Fixed
- **Antigravity Real Sidebar Title, Model, Effort & Clean Model List (macOS & Windows)**:
  - Đọc đúng tiêu đề hội thoại hiển thị trên sidebar từ `~/.gemini/antigravity/conversation_summaries.db`.
  - Lấy chính xác `model`, `effort` và nội dung `prompt` từ `<USER_REQUEST>` mới nhất trong `transcript.jsonl`, rút gọn mention `@[/path/to/file]` thành `@file`.
  - Loại bỏ trùng lặp ghi nhận theo từng model bucket, ẩn các model backend nội bộ và gom gọn chi tiết model dưới 2 nhóm quota thực tế.
- **Gemini Web Extension (`extension/` v2.7.6)**:
  - Loại bỏ ligature Material Icon (`keyboard_arrow_down`, `expand_more`, ...) khỏi tên model, chuẩn hoá Unicode tiếng Việt (`NFC`), và ánh xạ chính xác 3 mức effort Gemini (`Low` khi nhãn model không ghi mức, `Medium` cho `Trung bình`, `High` cho `Cao`).

---

## [2.7.5] - 2026-12-12 (Stable)

Phiên bản ổn định đồng bộ toàn bộ tính năng cho **macOS**, **Windows**, và **Companion Browser Extension v2.7.5**.

### Highlights
- **Trang Tổng quan thiết kế lại (macOS & Windows)**: banner cảnh báo hạn mức `≥ 80%`, thẻ **Antigravity tách 2 nhóm model** (Claude/GPT và Gemini), thẻ Claude/ChatGPT/Gemini có logo + thông tin tài khoản + vòng % 5h + thanh Tuần, biểu đồ 7 ngày chuyển đổi giữa **Lượt/ngày (cột chồng)** và **Mức dùng % (đường)**, mục "Gần đây", và thanh tab có logo từng công cụ.
- **Thông báo hạn mức v2 (macOS & Windows)**: chống spam bằng chu kỳ **epoch** (không phụ thuộc chuỗi đếm ngược), thang **80% → 90% → 95% → 100%** (mốc 100 = hết hạn mức chu kỳ), mỗi quota một thông báo (mức cao hơn thay thế mức thấp), nút **"Tôi đã biết"** tạm ngưng tới ngưỡng cao hơn.
- **ChatGPT Web gần real-time (macOS, Windows & Extension v2.7.5)**: bắt prompt trực tiếp trên `chatgpt.com`, ghi ngay lịch sử scope `Prompt`, poll chùm `6s–40 phút` (hỗ trợ Deep Research) và ghép tối đa 3 prompt vào dòng tăng % đầu tiên; poll nền 90s.
- **Extension đồng bộ Gemini không mở tab**: dùng iframe ẩn / offscreen document, tự đồng bộ khi máy thức dậy (`chrome.idle`).
- **Độ bền khi ngủ máy / hibernate**: log vòng đời (`~/Library/Logs/UsageFollow.log` trên macOS, `%LOCALAPPDATA%\UsageFollow\UsageFollow.log` trên Windows), vòng `accept` tự phục hồi, tự làm mới provider khi máy thức dậy (`willSleep`/`didWake` trên macOS, `WM_POWERBROADCAST` trên Windows).

---

## [2.7.5-beta-3] - 2026-12-12

### Fixed
- **Thông báo hạn mức bị spam**: khoá chống trùng dùng cả chuỗi đếm ngược reset ("còn 3 giờ 12 phút") nên mỗi lần poll bị coi là một chu kỳ mới. Nay chu kỳ chỉ đổi khi mức dùng thật sự reset (tụt mạnh); thông báo được lưu qua lần khởi động lại.
- **Đăng nhập Claude bằng Google trong cửa sổ nhúng (macOS)**: trước đây bấm "Continue with Google" báo "Popup was blocked" vì `WKWebView` không xử lý `window.open`. Nay cửa sổ nhúng cho phép popup (cửa sổ con dùng chung kho cookie tạm và tự đóng khi đăng nhập xong). Google vẫn có thể từ chối đăng nhập trong khung nhúng — khi đó dùng "Nhập từ trình duyệt".
- **Thang cảnh báo 80% → 90% → 95% → 100%** (trước: 80/95); chạm 100% báo "đã hết hạn mức chu kỳ" và chờ reset. Mỗi quota chỉ có một thông báo (identifier cố định): mức cao hơn thay thế mức thấp, không chồng nhau. App không tự xoá thông báo — chúng ở lại Trung tâm thông báo macOS cho tới khi người dùng xử lý.
- **Nút "Tôi đã biết"** trên thông báo cảnh báo: bấm sẽ đóng thông báo và tạm ngưng cảnh báo quota đó cho tới khi chạm ngưỡng cao hơn (80→90, 90→95; sau 95 là im lặng tới khi reset). Lần chạy đầu của logic mới ghi nhận ngầm các mức hiện có, không bắn lại hàng loạt.

### Changed
- **Trang Tổng quan thiết kế lại (macOS)**: banner cảnh báo ưu tiên (quota ≥ 80%), thẻ **Antigravity tách hai nhóm model** (Claude/GPT và Gemini, mỗi nhóm có vòng % và thanh 5h/Tuần), thẻ Claude/ChatGPT/Gemini có logo, **thông tin tài khoản** (email · gói) và vòng % 5h + thanh Tuần; biểu đồ **cột (lượt/ngày)** và **đường (% quota theo thời gian)** bằng Swift Charts; mục "Gần đây". **Thanh tab có logo** từng công cụ.

### Added
- **Windows đồng bộ toàn bộ tính năng beta-3**: nhận prompt ChatGPT Web + burst poll (6s–40 phút) + poll nền 90s; thông báo hạn mức v2 (epoch chống spam, thang 80/90/95/100%, nút "Tôi đã biết" qua giao thức `usagefollow://ack`); Trang Tổng quan thiết kế lại (banner cảnh báo, Antigravity tách 2 nhóm Claude/GPT & Gemini, vòng `ProgressRing`, biểu đồ 7 ngày Cột/Đường, thanh tab 6 cột kèm logo); log vòng đời `%LOCALAPPDATA%\UsageFollow\UsageFollow.log` và lắng nghe `WM_POWERBROADCAST` tự làm mới khi máy thức dậy.
- **ChatGPT Web prompt capture (extension 2.7.7)**: content script `content_chatgpt.js` cho `chatgpt.com` gửi prompt (tối đa 280 ký tự), tiêu đề/ID hội thoại và mô hình về app qua `127.0.0.1:47821` (không gửi đi nơi nào khác). Bộ chọn đã kiểm tra trên giao diện thật (ProseMirror `role=textbox`, nút gửi `type=submit`).
- **ChatGPT gần real-time (macOS)**: khi nhận prompt từ extension, app poll `wham/usage` theo chùm (6, 14, 28, 50, 90 giây) thay vì chờ chu kỳ; mức tăng % đầu tiên được ghép với prompt trong lịch sử (cửa sổ ghép 45 phút, poll tới 40 phút — phù hợp Deep Research). Chu kỳ nền giảm từ 180 s xuống 90 s.
- **Luôn ghi prompt + hội thoại**: mỗi prompt ChatGPT Web được ghi ngay vào lịch sử (scope `Prompt`, không phụ thuộc mức tăng %), kèm ID/tiêu đề hội thoại (tiêu đề tạm = đầu prompt nếu ChatGPT chưa đặt tên).

---

## [2.7.5-beta-2] - 2026-12-11

### Fixed
- **macOS thoát khi ngủ/gập máy**: tắt Automatic/Sudden Termination (Info.plist + `ProcessInfo`), bỏ qua SIGPIPE và đặt `SO_NOSIGPIPE`, vòng `accept` tự dựng lại socket thay vì dừng vĩnh viễn, xử lý `willSleep`/`didWake` (restart ingest server, refresh provider), log vòng đời tại `~/Library/Logs/UsageFollow.log`. Thêm `macos/install_keepalive.sh` (tuỳ chọn) để tự mở lại app nếu bị hệ thống kết thúc.
- **Extension Gemini**: lấy hạn mức nền bằng offscreen document, không cần mở trang Usage; đồng bộ ngay khi máy dậy (`chrome.idle`). Popup hiển thị phương thức và lỗi đồng bộ gần nhất.

### Removed
- Mở tab nền khi bấm "Đồng bộ" (extension không bao giờ tạo tab để đồng bộ nữa), hàm `fetch('/usage')` không còn hoạt động.

---

## [2.7.5-beta-1] - 2026-12-06

### Fixed
- **macOS Antigravity refresh deadlock**: `runCmd` đọc output trước khi chờ tiến trình (timeout 8s), tránh treo khi `ps -ax` vượt bộ đệm pipe 64 KB khiến Antigravity luôn "Ngoại tuyến" và không hiện % 5h/7d.

### Changed
- **Windows**: nâng cấp `antigravity_service.rs` (hook `.ps1` đọc `transcript_path`, `HookMetaCache`), `ui.rs`, `notify.rs`, `ingest_server.rs`.
- **Extension (v2.7.5)**: cập nhật `background.js`, `content_gemini.js`, `popup.html/js`.
- **macOS**: cập nhật `Views.swift`.

---

## [2.7.4] - 2026-12-06

### Changed
- **macOS Menu Bar Native Ticker**:
  - Xóa nền capsule tối (vùng đệm) trên thanh menu macOS; `[Logo AI] + text` nay hiển thị trực tiếp gọn gàng trên thanh menu gốc của macOS với tự động tương phản Light/Dark (giữ nguyên nhịp 3.0 giây/mốc và icon `stopwatch` ở trạng thái chờ).

---

## [2.7.3] - 2026-12-06

### Added
- **ChatGPT SQLite Event Logging, History Filter & 30-Day Window Support (macOS & Windows)**:
  - Ghi nhận tự động các biến động hạn mức ChatGPT (`>= 0.05%`) vào SQLite `usage_events`, bổ sung bộ lọc **ChatGPT** trong tab Lịch sử.
  - Hỗ trợ đầy đủ cửa sổ **30 ngày (`30d limit`)** của gói ChatGPT Free (và tổng quát `Nd limit`) trên Tổng quan, tab ChatGPT và macOS menu bar dark-pill ticker (`(30d)` / `(1w)`).
- **Clear Conversation vs Prompt Separation**:
  - Phân tách trực quan `💬 Hội thoại:` và `▸ Prompt:` trên thẻ sự kiện trong tab Lịch sử (cả macOS & Windows).

### Fixed
- **Antigravity 2.0 Hook & Quota Display (macOS)**:
  - Nâng cấp hook đăng ký thêm `UserPromptSubmit` và đọc `transcript_path` để lấy chính xác `model`, `effort`, tiêu đề hội thoại và nội dung prompt; định tuyến qua `agyService.ingestHookEvent(...)` loại bỏ dòng rỗng `0.0 -> 0.0`.
  - Khôi phục thứ tự ưu tiên endpoint quota (`cloudcode-pa.googleapis.com` → `daily-cloudcode-pa.googleapis.com` → `sandbox`), hỗ trợ `projectId`, cả camelCase/snake_case và hiển thị `quotaNote` chẩn đoán rõ ràng.
- **Gemini Chrome Extension Silent Sync (`extension/` v2.7.3)**:
  - Quét ngầm `/usage` bằng hidden `0x0` same-origin `<iframe>` bên trong tab Gemini đang mở — không còn tự bật tab mới trên thanh tab Chrome.
  - Chặn tiêu đề giả `"Cách sử dụng"` / `"Usage"` / `"Gemini"` và chuyển `UsageSync` sang sync-only để không tạo dòng lịch sử `0.0 -> 0.0`.

---

## [2.7.2] - 2026-12-06

### Fixed
- **macOS Keychain Prompt Elimination (`Keychain.swift`)**:
  - Loại bỏ hoàn toàn tình trạng macOS hỏi mật khẩu Keychain lặp đi lặp lại sau mỗi lần khởi động lại hoặc tự động cập nhật (do chữ ký ad-hoc đổi CDHash).
  - Chuyển lưu trữ bí mật cục bộ sang kho mã hoá **AES-256-GCM (`CryptoKit`)** tại `~/Library/Application Support/UsageFollow/secrets.enc` với quyền POSIX `0600` (chỉ chủ sở hữu đọc/ghi), khóa dẫn xuất từ `IOPlatformUUID` kèm bộ nhớ đệm `NSLock` trong RAM.

---

## [2.7.1] - 2026-12-06

### Added
- **macOS Menu Bar Idle Stopwatch & Dark Capsule Pill Ticker**:
  - Chế độ chờ gọn gàng chỉ hiển thị biểu tượng đồng hồ bấm giờ (`stopwatch`, tự thích ứng Light/Dark menu bar), bỏ văn bản thường trực trên thanh menu.
  - Khi phát sinh mức tiêu thụ ở bất kỳ AI nào (**Claude**, **Antigravity**, **Gemini**, **ChatGPT**), hiển thị pill bo tròn tối kèm **logo chính thức** của từng AI theo 3 mốc (mỗi mốc 3.0 giây): `-X% (5h)` / `Reset! (5h)` → `còn Y% (5h)` → `còn Z% (1w)` rồi tự động quay về icon `stopwatch`.
- **Antigravity 2.0 macOS 1-Click Hook**:
  - Bổ sung nút **"Cài Hook Antigravity 2.0"** trong tab Antigravity (`~/.gemini/config/usage_follow_bridge.sh` + đăng ký `SessionStart`/`Stop` trong `~/.gemini/config/hooks.json`) và runtime endpoint bridge qua `IngestServer` (`antigravity_ls_address` / `antigravity_csrf_token`).

### Fixed
- **Antigravity Cloud OAuth & Quota Groups trên macOS**:
  - Ưu tiên endpoint `https://daily-cloudcode-pa.googleapis.com` khớp với Antigravity 2.38.0, giữ lại tài khoản có `refresh` token ngay cả khi `access_token` trống và tự động làm mới token 1 lần khi gặp HTTP 401.
  - Tách độc lập `fetchQuotaGroups` (`retrieveUserQuotaSummary`) để luôn lấy đủ hạn mức 5h / Weekly cho cả **Gemini Models** và **Claude and GPT models** ngay cả khi `loadCodeAssist`/`fetchAvailableModels` lỗi.
  - Bổ sung theo dõi toàn bộ `quotaGroups` vào **Menu Bar Ticker** và **Native Notifications** (80% / 95% / Reset).

---

## [2.7.0] - 2026-12-06

### Added
- **Cross-Device Cloud Sync via Google Drive (`My Drive/UsageFollow/`)**:
  - Đồng bộ 2 chiều lịch sử sử dụng (`usage_events`) giữa **macOS** và **Windows** bằng nhật ký delta append-only (`events_<device_id>_<YYYY-MM>.jsonl`) chống trùng lặp qua `event_uid` (SHA-256 / UUIDv4) — tuyệt đối không đồng bộ file SQLite nhị phân hay token/sessionKey.
  - Đăng nhập Google OAuth loopback (PKCE `S256`, scope `drive.file` + `userinfo.email`, lưu Client ID/Secret & token cục bộ trong macOS Keychain / Windows DPAPI).
  - Push tức thì theo sự kiện (~2s debounce) và Pull siêu nhẹ qua Google Drive `changes.list` + HTTP `Range: bytes=<offset>-`, hiển thị danh sách thiết bị đang liên thông (`devices.json`), tự nén tháng cũ sang `.jsonl.gz`, tuỳ chọn `sync_prompts` và lưu trữ (`90 ngày / 1 năm / Tất cả`).
  - Tab **Lịch sử** hiển thị badge thiết bị (`macOS` / `Windows`) kèm bộ lọc nhanh **Tất cả máy** / **Chỉ máy này**, sắp xếp chuẩn đa thiết bị `ORDER BY timestamp DESC, id DESC`.
- **0-Click In-App Auto-Updater (App + Browser Extension)**:
  - Tự động kiểm tra bản mới qua GitHub Releases (`dbao8425/UsageFollow`, `update-manifest.json`), hỗ trợ chọn kênh **Stable** / **Beta**, so sánh SemVer chuẩn và bắt buộc xác thực **SHA-256** trước khi cài.
  - **macOS**: tự tải `UsageFollow-macOS.zip`, kiểm tra chữ ký `codesign`, thay thế `UsageFollow.app` có rollback `.bak` và tự khởi động lại.
  - **Windows**: hỗ trợ cả bản Installer (`UsageFollow_Setup_vX.Y.Z.exe` chạy im lặng `/VERYSILENT`) và bản Portable (`UsageFollow.exe` swap tự động).
  - **Browser Extension 0-Click Auto-Reload (`extension/` v2.7.0)**: app tự giải nén `UsageFollow-Extension.zip` vào thư mục cố định (`~/Library/Application Support/UsageFollow/extension/` trên macOS, `%LOCALAPPDATA%\UsageFollow\extension\` trên Windows); `background.js` kiểm tra `extension_version` qua `/api/health` và tự gọi `chrome.runtime.reload()` có chống vòng lặp + banner fallback mở `chrome://extensions`.
- **Native System Notifications (80% / 95% / Reset)**:
  - Bắn thông báo hệ điều hành (`UNUserNotificationCenter` trên macOS / Windows Toast Notification trên Windows) khi bất kỳ AI nào (**Claude, Antigravity, Gemini, ChatGPT**) chạm ngưỡng **≥ 80%**, **≥ 95%**, hoặc **vừa Reset**, chống spam theo chu kỳ trong `sync_state` và bật/tắt trong Cài đặt.
- **4 AI Providers & Reliability Upgrades**:
  - Bổ sung theo dõi **ChatGPT** song song với **Claude**, **Antigravity**, và **Gemini**.
  - Chuẩn hoá **Claude** trên macOS (nhận diện model/prompt từ cả Claude Web & Claude Code CLI JSONL và web ingest qua `UsageService.ingestWebUsage`) và **Antigravity Cloud OAuth** (`retrieveUserQuotaSummary` + sandbox fallback).
  - Sửa lỗi tự động quét ngầm `/usage` của Extension (không còn bị heartbeat đóng sớm tab ẩn, hỗ trợ đa tài khoản `/u/N/usage`).
- **GitHub Actions Release Pipeline (`.github/workflows/release.yml`)**: Tự động build song song macOS, Windows (Portable + Inno Setup Installer) và Extension, tạo `checksums.sha256` + `update-manifest.json` và phát hành GitHub Release khi đẩy tag `v*`.

---

## [2.6.0] - 2026-12-05

### Added
- **Dashboard `Tổng quan` Redesign (Windows WinUI 3 & macOS Apple Liquid Glass)**:
  - Hàng **3 KPI Tiles** hiển thị song song trạng thái của **Claude**, **Antigravity** và **Gemini** với độ chính xác 2 chữ số thập phân (`XX.XX%`, lượt `5h / 7d`).
  - Thẻ **Phiên 5 giờ & 7 ngày** thống nhất cho cả 3 AI kèm thanh tiến trình và bộ đếm thời gian reset.
  - Thẻ phân tích **SQLite 7 ngày gần nhất**: `top_models_recent` (Top 5 model) và `surface_breakdown_recent` (Desktop App / Web Browser / IDE), kèm danh sách 5 hoạt động gần nhất và nút chuyển nhanh sang tab Lịch sử.
- **Antigravity Cloud Mode (Dual-Fetch)**:
  - Kết nối đa tài khoản Antigravity bằng Google OAuth Bearer Token qua `https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist` và `fetchAvailableModels` (hỗ trợ import 1-Click từ `gcloud auth print-access-token` hoặc dán Bearer Token thủ công, lưu bảo mật trong DPAPI/Keychain).
  - Bổ sung bộ đếm lượt sử dụng `turn_count_5h` và `turn_count_7d` từ SQLite.
- **Upgraded Gemini Usage Monitor Extension (`extension/` v2.6.0)**:
  - Tính toán cửa sổ trượt **5 giờ & 7 ngày** theo từng tài khoản Google One trong `chrome.storage.local` với preset gói (`AI Pro`, `AI Ultra`, `Free`).
  - **Draggable Floating Mini-Overlay** trên `https://gemini.google.com/*` (bật/tắt được, lưu vị trí kéo-thả, tự thích ứng Light/Dark theme, hiển thị thanh tiến trình 5h/7d 2 chữ số thập phân + đếm ngược reset).
  - Đồng bộ tức thì khi gửi prompt và heartbeat mỗi 30 giây (`scope: "Sync"`) về `127.0.0.1:47821/api/ingest` mà không tạo bản ghi trùng trong SQLite.
- **Release Snapshot `releases/v2.6.0/`**: Đóng gói bản phát hành v2.6.0 cho `windows/`, `macos/`, và `extension/`.

---

## [2.5.1] - 2026-12-05

### Added
- **Gemini Web Chrome/Edge Companion Bridge (`extension/`)**:
  - Extension Manifest V3 tự động theo dõi lượt sử dụng Google One / Gemini Web trên `https://gemini.google.com/*` (nhận diện tài khoản, model, effort, tiêu đề hội thoại, prompt và cảnh báo giới hạn) và đồng bộ trực tiếp về Local HTTP Ingest Server (`127.0.0.1:47821`).
  - Cài đặt 2 bước qua **Load unpacked** (có nút mở nhanh thư mục `extension/` trong tab Gemini), loại bỏ hoàn toàn việc ghi nhận thủ công (zero manual logging).
  - Bổ sung bộ đếm `prompt_count_5h`, `prompt_count_24h`, `last_model`, `last_effort`, `limit_warning` trên từng tài khoản Gemini và tự động làm mới snapshot UI mỗi 5 giây.
- **Antigravity 2.0 Desktop Support**:
  - Hỗ trợ dual CSRF headers và fallback endpoint `ConversationService/ListConversations` khi kết nối Antigravity 2.0 Desktop, hiển thị `connection_mode` và danh sách `recent_conversations`.
  - Bổ sung nút cài đặt **1-click hook** (`usage_follow_bridge.ps1` tại `~/.gemini/antigravity/`) để tự động chuyển tiếp endpoint & CSRF token về `127.0.0.1:47821`.

### Removed
- Loại bỏ form ghi nhận Gemini thủ công khỏi Windows UI để chuyển sang đồng bộ tự động qua Companion Bridge.

---

## [2.5.0] - 2026-12-05

### Added
- **Multi-Account Support**: Quản lý nhiều tài khoản cho cả **Claude**, **Antigravity** và **Gemini** với nhãn tùy chỉnh, trạng thái bật/tắt và xoá tài khoản.
- **Separate Gemini Pool**: Bổ sung tab **Gemini** tách biệt hoàn toàn pool hạn mức với Antigravity, hỗ trợ lưu tài khoản, kiểm tra model qua Gemini API và ghi nhận phiên thủ công.
- **SQLite History Database**:
  - Windows (`rusqlite` bundled) và macOS (`SQLite3`) dùng chung lược đồ `accounts` và `usage_events`.
  - Ghi nhận đầy đủ `model` (kèm version), `effort`, `scope`, `conversation_id`, `conversation_title`, `prompt_content`, `surface`, `old_percent`, `new_percent`, `delta_percent`, `remaining_percent`, `resets_at`.
  - Hỗ trợ xuất file CSV (`usage_export_*.csv`) và mở nhanh thư mục database.
- **Event-Driven Surface Detection**: Tự động nhận diện ứng dụng đang tương tác (Claude Desktop, Antigravity IDE, Trình duyệt, Terminal...) khi ghi nhận sự kiện sử dụng mà không polling nền tốn tài nguyên.
- **2-Decimal Precision**: Hiển thị và làm tròn tất cả chỉ số phần trăm với **2 chữ số thập phân** (`0.00%`, `+0.00%`) trên cả Windows và macOS.
- **macOS Native Apple Liquid Glass**: Nâng cấp giao diện SwiftUI với `GlassEffectContainer`, `.glassEffect(...)`, `.glassEffectID(...)`, `.buttonStyle(.glass)` / `.glassProminent` cho macOS 26+ (kèm fallback `.regularMaterial`).

### Changed
- Nâng cấp bố cục giao diện 5 tab: `Tổng quan`, `Claude`, `Antigravity`, `Gemini`, `Lịch sử`.
- Tự động di chuyển (migrate) cấu hình legacy (DPAPI/Keychain `sessionKey`) sang cấu trúc multi-account + SQLite.
- Đồng bộ bản dựng và bộ cài đặt vào `releases/v2.5.0/windows/` và `releases/v2.5.0/macos/`.

---

## [2.0.0] - 2026-12-05

### Changed
- **Rebrand to Usage Follow**: Đổi tên từ *ClaudeUsage* sang **Usage Follow**.
- **Windows Native WinUI 3**: Viết lại ứng dụng Windows bằng **Rust + `windows-reactor` (WinUI 3 + Mica)**, loại bỏ hoàn toàn WebView2 và `WebView2Loader.dll`.
- **Antigravity Integration**: Bổ sung theo dõi hạn mức **Antigravity** (Prompt Credits và quota từng model qua `language_server` cục bộ hoặc Port + CSRF Token thủ công) trên cả Windows và macOS.

---

## [1.0.0] - 2026-11-18

### Added
- Phát hành **ClaudeUsage v1.0.0** cho Windows (`ClaudeUsage.exe`, `ClaudeUsage_Setup_v1.0.0.exe`) và macOS (`ClaudeUsage.app`).
- Hỗ trợ đồng bộ `sessionKey` từ Claude Desktop / Trình duyệt và theo dõi hạn mức phiên 5 giờ, hàng tuần, Opus, Sonnet.
