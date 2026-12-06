Usage Follow v2.7.0 — Windows Binaries
======================================

Windows v2.7.0 binaries (`UsageFollow.exe` portable and `UsageFollow_Setup_v2.7.0.exe` Inno Setup installer)
are built automatically via GitHub Actions (`.github/workflows/release.yml`) when git tag `v2.7.0` is pushed,
and published directly to GitHub Releases:

  https://github.com/dbao8425/UsageFollow/releases/tag/v2.7.0

To build locally on Windows:
  cd windows
  cargo build --release
  iscc setup.iss
