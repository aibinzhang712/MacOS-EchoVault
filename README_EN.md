# EchoVault

<p align="center">
  <strong>Native macOS Menu Bar Dual-Track Meeting Recorder, Structured Archiver &amp; Workflow CLI for Apple Silicon</strong>
</p>

<p align="center">
  <a href="README.md">简体中文</a> | English
</p>

<p align="center">
  <img alt="Platform" src="https://img.shields.io/badge/platform-macOS%2027.0%2B%20(Apple%20Silicon)-111111?logo=apple">
  <img alt="Swift" src="https://img.shields.io/badge/Swift-5.9%2B%20%7C%20Zero%20Dependencies-F05138?logo=swift&logoColor=white">
  <img alt="Version" src="https://img.shields.io/badge/version-2.10.0-2563EB">
  <img alt="License" src="https://img.shields.io/badge/license-Apache%202.0-16A34A">
</p>

EchoVault is a pure-native Swift / SwiftUI / AppKit / Core Audio menu bar recorder for Apple Silicon Macs — **zero third-party dependencies, 100% local, zero telemetry**. It simultaneously captures your **microphone** and **global system audio**, handles seamless Bluetooth/speaker hot-swapping, offers a hardware Notch Island and Privacy Mode, protects against crashes and disk-full events, archives recordings into structured folders with optional inbox chunking for AI transcription pipelines, and ships with `echovault-ctl` for post-transcription retitling and reorganization.

> Note: System audio capture is global—sound played by other apps during a recording may also be captured.

<p align="center">
  <img src="docs/screenshots/hero-showcase.png" alt="EchoVault Overview: Hardware Notch Island, Menu Bar Control Center, and Save & Categorize Sheet" width="100%">
</p>

---

## Highlights

- **Pure-Native Dual-Track Audio Engine**: Uses Core Audio Process Tap for global system audio and `AVCaptureSession` for microphone input, aligned via host monotonic timestamps with a 350 ms device-change debounce window and echo-aware `VoiceLevelBalancer` AGC. Switching between built-in speakers, AirPods, or USB audio never stops the recording.
- **macOS 27 Native UI & Hardware Notch Island**: Control-Center-style popover, hardware Notch Island pinned across fullscreen Spaces (automatically falling back to a floating top pill on non-notch/external displays), live dual-track mirrored waveform, and 3-second debounced call detection (WeChat, Feishu/Lark, Tencent Meeting, DingTalk, Zoom, FaceTime, Teams, and browser calls).
- **Privacy Mode**: Built for screen sharing and in-person demos. Hides the Notch Island, floating pill, menu bar timer/red dot, chimes, haptics, call prompts, and auto-opened save sheet, replacing them with a subtle static tinted menu bar glyph (4 adaptive tints).
- **Structured Vault + Quick Save + Inbox Pipeline**:
  - **Vault Archiving** organizes files into `YYYY/YYYY-MM/Category/[Customer]/recording.m4a` with a keyboard-first naming panel and auto-save countdown.
  - **Quick Save** saves flat `.m4a` files directly to a chosen folder without touching Vault history or Inbox delivery.
  - **Optional Inbox Delivery & Preprocessing** streams copies through native `AVAudioConverter` into 24 kHz / 64 kbps mono chunks (~25 min each), verifies every output, publishes atomically, and writes a batch completion manifest (`.echovault_complete_<job-id>.json`).
- **Crash, Sleep & Disk-Full Resilience**: Continuous AAC recovery stream, automatic spill-to-disk backlog (`Backlog/`) when writer lags ~4 s, up to ~120 s emergency in-memory buffer per channel, rolling ~576 KiB checksummed 3-channel 16-bit crash tail with overlap-verified auto-splicing, and embedded Touch ID discard protection (`LocalAuthenticationEmbeddedUI`).
- **Unified Catalog & `echovault-ctl` CLI**: One UUID links recovery sessions, permanent Vault masters, Inbox chunks, and recent recordings. Downstream transcription agents can look up cleared Inbox chunks and safely rename/re-file the Vault master with live/offline app sync.
- **Flexible Triggers**: Customizable global shortcut (default `⌥R`) plus optional single-key hold and triple-tap triggers with an isolated key-testing mode.

---

## Screenshots

### Menu Bar Control Center & Embedded Touch ID Discard Protection

<table>
  <tr>
    <td align="center" width="33.3%">
      <img src="docs/screenshots/popover-idle-light.png" alt="Menu Bar Popover (Idle, Light Glass)" width="100%"><br>
      <sub><b>Idle (Light Glass)</b><br>Active mic &amp; output routing with one-click start</sub>
    </td>
    <td align="center" width="33.3%">
      <img src="docs/screenshots/popover-recording-dark.png" alt="Menu Bar Popover (Recording, Dark Glass)" width="100%"><br>
      <sub><b>Recording (Dark Glass)</b><br>Live mirrored dual-track waveform, discard, stop &amp; quick save</sub>
    </td>
    <td align="center" width="33.3%">
      <img src="docs/screenshots/popover-touchid-dark.png" alt="Embedded Touch ID Discard Protection in Popover" width="100%"><br>
      <sub><b>Embedded Touch ID Protection</b><br>Inline biometric confirmation while recording continues</sub>
    </td>
  </tr>
</table>

### Hardware Notch Island (All 6 States)

<p align="center">
  <img src="docs/screenshots/notch-island-states.png" alt="EchoVault Hardware Notch Island in 6 adaptive states" width="100%">
</p>

### Save & Categorize Sheet & Permanent Discard Guard

<table>
  <tr>
    <td align="center" width="33.3%">
      <img src="docs/screenshots/save-sheet-light.png" alt="Save & Categorize Sheet (Light)" width="100%"><br>
      <sub><b>Light Appearance</b><br>Recent topic/customer chips, category pills &amp; auto-save countdown</sub>
    </td>
    <td align="center" width="33.3%">
      <img src="docs/screenshots/save-sheet-dark.png" alt="Save & Categorize Sheet (Dark)" width="100%"><br>
      <sub><b>Dark Appearance</b><br>Live archive path preview &amp; per-recording inbox delivery toggle</sub>
    </td>
    <td align="center" width="33.3%">
      <img src="docs/screenshots/save-touchid-dark.png" alt="Save Sheet Embedded Touch ID Protection" width="100%"><br>
      <sub><b>Touch ID Discard Guard</b><br>Prevents accidental deletion with Touch ID / Watch / password</sub>
    </td>
  </tr>
</table>

### Call Detection HUD & Non-Notch Floating Pill

<p align="center">
  <img src="docs/screenshots/hud-call-and-pill.png" alt="Call Detection HUD and Non-Notch Floating Pill" width="100%">
</p>

### Native macOS 27 Preferences & First-Launch Onboarding

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/settings-recording-dark.png" alt="Preferences: Recording, Privacy Mode & Touch ID" width="100%"><br>
      <sub><b>Recording &amp; Privacy</b> · Formats, AGC, Bluetooth A2DP, Privacy Mode tints &amp; Touch ID</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/settings-storage-light.png" alt="Preferences: Storage, Inbox Preprocessing & Quick Save" width="100%"><br>
      <sub><b>Storage &amp; Inbox Pipeline</b> · Vault, 25-min mono preprocessing, Quick Save &amp; crash safety</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/settings-shortcuts-dark.png" alt="Preferences: Global Shortcuts & Single-Key Gestures" width="100%"><br>
      <sub><b>Shortcuts &amp; Single-Key Triggers</b> · Global combo, hold/triple-tap sliders &amp; sheet hotkeys</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/settings-general-light.png" alt="Preferences: General & Menu Bar Icon Styles" width="100%"><br>
      <sub><b>General</b> · 4 SF Symbols menu bar icons, hover-to-open delay &amp; compatibility mode</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/screenshots/settings-categories-light.png" alt="Preferences: Categories & Customer Management" width="100%"><br>
      <sub><b>Categories &amp; Customers</b> · Drag-to-reorder categories, inline rename &amp; saved customers</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/screenshots/onboarding-light.png" alt="First-Launch 3-Step Onboarding" width="100%"><br>
      <sub><b>3-Step Onboarding</b> · Output format guide, permissions &amp; storage confirmation</sub>
    </td>
  </tr>
</table>

---

## Requirements

| Requirement | Specification |
|---|---|
| Hardware | Apple Silicon Mac (`arm64`) |
| macOS | macOS 27.0 or later |
| Building from Source | Xcode 27.0+, optional [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) |

---

## Installation

### Option 1: Download Prebuilt DMG (Recommended)

1. Download `EchoVault-<version>-arm64.dmg` from [GitHub Releases](https://github.com/aibinzhang712/MacOS-EchoVault/releases) (current: `2.10.0`, build `35`).
2. If upgrading, finish any active recording, save pending items, and quit the older version first.
3. Open the DMG and drag `EchoVault.app` into `/Applications`.

> **Ad-hoc Signature & Gatekeeper**: Release builds are locally ad-hoc signed and not Apple-notarized. If macOS blocks the first launch, clear the quarantine attribute or click **Open Anyway** in **System Settings → Privacy & Security**:
> ```bash
> xattr -cr /Applications/EchoVault.app
> ```
> macOS may ask you to re-grant audio permissions after replacing the app bundle.

### Option 2: Build from Source

```bash
git clone https://github.com/aibinzhang712/MacOS-EchoVault.git
cd MacOS-EchoVault

# Optional: install XcodeGen if you edit project.yml
brew install xcodegen

# Generate project, build Release, and package into dist/ (does not launch the app)
./scripts/setup_and_build.sh
```

To build the `.app` without creating a DMG:

```bash
SKIP_DMG=1 ./scripts/setup_and_build.sh
```

### Permissions & Privacy

On first launch, onboarding confirms your Vault directory (default: `~/Documents/MeetingAudioArchive`). Inbox delivery is off by default for fresh installs until you pick an inbox folder.

| Permission | Purpose | Required |
|---|---|---|
| Microphone | Capture your voice input | Yes |
| System Audio Recording Only | Capture global output via Core Audio Process Tap | Yes |
| Input Monitoring | Only needed if single-key hold/triple-tap start is enabled; detects key gestures only, never logs typed content | Optional |

---

## Audio Output Formats

| Format | Spec | Channel Layout |
|---|---|---|
| Natural Stereo (Default) | 48 kHz, 128 kbps AAC | Preserves stereo system L/R with centered microphone |
| Split Channels | 48 kHz, 96 kbps AAC | Left = Microphone, Right = Mixed System Audio |
| Compact Mono | 24 kHz, 64 kbps AAC | Microphone and system audio mixed to mono |

- Choose **Split Channels** and disable Inbox preprocessing if your downstream workflow requires separate speaker channels.
- When Inbox preprocessing is enabled, EchoVault streams copies into 24 kHz mono / 64 kbps chunks (~25 min max) via native `AVAudioConverter` while keeping the original Vault archive untouched. An optional custom Python script can be placed at `~/Library/Application Support/EchoVault/scripts/prep_audio.py`.

---

## Post-Transcription Organization (`echovault-ctl`)

Every recording shares a single UUID across recovery, permanent storage, delivery jobs, and recents, tracked in `~/Library/Application Support/EchoVault/RecordingCatalog.json`. Even after a transcription pipeline deletes Inbox chunks, `echovault-ctl` can resolve the original Vault master by chunk filename or UUID.

```bash
ctl="/Applications/EchoVault.app/Contents/MacOS/echovault-ctl"

# Inspect existing categories and unlabeled recent recordings
"$ctl" categories --json
"$ctl" list --unlabeled --limit 20 --json

# Resolve a recording from an Inbox chunk filename
part="20260209_0807_日常沟通_part01_00m-25m_64k_mono.m4a"
"$ctl" lookup --inbox "$part" --json

# Preview rename & re-filing without mutating disk or catalog
"$ctl" retitle --inbox "$part" \
  --topic "Store Rollout Plan" \
  --category "项目评审" \
  --customer "Acme Corp" \
  --dry-run --json

# Apply reorganization with audit metadata
"$ctl" retitle --inbox "$part" \
  --topic "Store Rollout Plan" \
  --category "项目评审" \
  --customer "Acme Corp" \
  --actor "transcription-agent" \
  --note "Verified transcript" \
  --json
```

- `lookup` and `retitle` accept `--id`, `--inbox`, or `--vault`. Pre-2.10 recordings can be targeted with `--vault <path>` and registered on first actual retitle.
- Vault reorganization preserves original year/month directories, timestamp prefix, and file extension. Pass `--clear-customer` (or `--customer ""`) to remove a customer folder, and `--allow-new-category` to create a new category.
- Running instances update recents, categories, and customer suggestions via a UUID-only notification; offline changes reconcile on next launch. Set `--app-support <dir>` or `ECHOVAULT_APP_SUPPORT_DIR` to isolate test state.

---

## Crash Recovery & Reliability

Open **Pending** from the menu bar to inspect unconfirmed, recovered, or pending delivery items.

- **Recovery Store**: `~/Library/Application Support/EchoVault/Recovery/`. Active and unconfirmed sessions stay in isolated session directories; do not delete them before verifying recovered audio.
- **Backlog Spill & Emergency Memory**: Normal recording touches only a small working set of memory pages. If writing falls ~4 s behind, older samples spill into `Backlog/` segments and are verified before releasing ring buffer space (~33 MiB/min when both tracks lag; new spills pause when free space ≤ 128 MiB). If spill storage is unavailable, memory buffers up to ~120 s per channel.
- **Rolling Crash Tail**: A ~576 KiB rolling file records checksummed 16-bit 3-channel (Mic, System L, System R) tail blocks using LZ4, lossless delta, or raw PCM. After a forced termination, EchoVault verifies timestamps, session identity, and audio overlap to auto-splice or rebuild short clips into **Pending**, or retains the raw AAC + 3-channel CAF intact whenever alignment cannot be proven.
- **Limits**: Hardware dropouts, hard power loss, or unwriteable disks can still cause missing audio; files or completion manifests alone cannot prove zero-gap capture.

---

## Project Structure & Testing

```text
MacOS-EchoVault/
├── project.yml                  # XcodeGen project specification
├── Sources/
│   ├── App/                     # Entry point, AppState, permissions, debug preview harness
│   ├── CoreAudio/               # Process Tap, MicCaptureEngine, RingBuffer, DeviceMonitor, AGC
│   ├── Recorder/                # Coordinator, Archiver, Recovery/Splice, Delivery, Preprocessor, Catalog
│   ├── UI/                      # Design System, Popover, Notch Island, Save Sheet, HUDs, Settings, Onboarding
│   └── Resources/               # App & menu bar icon assets
├── CLI/                         # echovault-ctl command-line tool
├── scripts/                     # Build/DMG packaging scripts & offline regression suite
└── docs/                        # Release history, audit fix list & resource/integrity test reports (Chinese)
```

```bash
# Build Release, verify ad-hoc signature & build DMG + SHA-256 build manifest
VERIFY_SIGNATURE=1 ./scripts/package_dmg.sh

# Run offline regression suite (synthetic audio, isolated temp dirs)
./scripts/test_offline.sh
```

---

## Documentation (Chinese)

- [Current Product Spec (PRD)](EchoVault%20PRD%20文档.md)
- [2.9.3 Full-App Resource Benchmark](docs/2.9.3-完整应用资源实测.md)
- [2.9.2 Recording & Resource Tests](docs/2.9.2-录音与资源测试.md)
- [2.9.1 Comprehensive Test Report](docs/2.9.1-全面测试报告.md)
- [2.9.0 34-Item Fix Checklist](docs/2.9.0-修复清单.md)
- [Version History](docs/历史版本记录.md)
- [Contributing Guide](CONTRIBUTING.md)

---

## Acknowledgements & License

- Hardware Notch Island geometry and window layout are adapted from **用量助手** (`NotchUsage.swift`, Apache-2.0). See [NOTICE](NOTICE) for attribution details.
- Licensed under the [Apache License 2.0](LICENSE).
