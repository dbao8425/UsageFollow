Usage Follow v2.7.5-beta-2 — Windows Binaries
======================================

Windows v2.7.5-beta-2 binaries (`UsageFollow.exe` portable and `UsageFollow_Setup_v2.7.5-beta-2.exe` Inno Setup installer)
are built automatically via GitHub Actions (`.github/workflows/release.yml`) when git tag `v2.7.5-beta-2` is pushed,
and published directly to GitHub Releases:

  https://github.com/dbao8425/UsageFollow/releases/tag/v2.7.5-beta-2

To build locally on Windows:
  cd windows
  cargo build --release
  iscc setup.iss
