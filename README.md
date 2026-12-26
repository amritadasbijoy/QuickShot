# QuickShot

A fast, local-first, native macOS menu bar screenshot, OCR, and screen recording utility (inspired by CleanShot X, Shottr, and Xnapper). Built with **Swift 6**, **SwiftUI**, **AppKit**, and **ScreenCaptureKit** for **macOS 15.0+**.

Everything runs **100% offline** with zero network calls, zero telemetry, and no App Store sandbox.

---

## 1. Quick Start (Build, Test, Install)

### Prerequisites
* macOS 15.0+
* Xcode 16+
* `xcodegen` (`brew install xcodegen`)
* Your Apple Development signing certificate (Team ID `SC4B4GW5M2` in `project.yml`)

### Generate Xcode Project
```bash
xcodegen generate
```

### Run All Unit Tests (27 tests)
```bash
xcodebuild \
  -project QuickShot.xcodeproj \
  -scheme QuickShot \
  -destination "platform=macOS" \
  -derivedDataPath ./DerivedData \
  test
```

### Build & Install Signed Release to `/Applications/QuickShot.app`
```bash
./scripts/install.sh
```
> **Important:** Always run QuickShot from the same fixed path (e.g., `/Applications/QuickShot.app`) with your Apple Development certificate (**never ad-hoc**), and never change `PRODUCT_BUNDLE_IDENTIFIER` (`com.amrita.quickshot`). Changing bundle ID, signing identity, or path causes macOS to reset Screen Recording / Accessibility / Microphone permissions.

---

## 2. How QuickShot Works (Architecture)

QuickShot runs as a menu bar agent (`LSUIElement = true`) with no Dock icon by default:
* **Activation policy switching:** Stays `.accessory` in the background; automatically switches to `.regular` whenever a regular window (Welcome, Settings, Annotation Editor, Recording Preview) is open, and returns to `.accessory` when the last one closes.
* **AppKit vs SwiftUI split:**
  * **AppKit** owns system-level windows: full-screen `.screenSaver` selection overlays, non-activating floating Quick Access cards, always-on-top pinned screenshot windows, recording border/control panels, and native `NSDraggingSource` drag-and-drop.
  * **SwiftUI** owns the Annotation Editor shell, Background Inspector, Settings, Capture History popover, Welcome guide, and Recording Preview/Trim window.

### Main Capture Flow
```text
Global Carbon Hotkey (or Menu Bar)
  → PermissionManager (verifies Screen Recording)
  → StillCaptureEngine / VideoRecorderEngine / ScrollingCaptureEngine
  → SelectionOverlayWindow (one frozen overlay per display)
  → QuickAccessPanel (stacking corner cards: Auto-Copy, Drag PNG, Edit, Save, Pin, OCR, Delete)
  → EditorWindow / PinnedWindowManager / HistoryStore (~/Library/Application Support/QuickShot/)
```

---

## 3. Critical Rules & Technical Conventions (For Future Edits / AI Assistants)

If you or another AI assistant modify this codebase, preserve these invariants:

1. **Single Coordinate Helper (`Capture/CoordinateSpace.swift`):**
   * AppKit uses bottom-left origin; ScreenCaptureKit/Quartz uses top-left origin; displays have independent backing scale factors (`1x`, `2x`, etc.).
   * **All** annotations are stored in **image pixels with a top-left origin**.
   * **All** coordinate conversions MUST live in `Capture/CoordinateSpace.swift`. Do not add ad-hoc Y-flips elsewhere.
   * Selections are strictly clamped to a single display.
2. **Preview and Export Share One Renderer (`Editor/ImageCompositor.swift`):**
   * Both the live Editor preview and final PNG/JPEG/Clipboard export call `ImageCompositor.render(baseImage:document:)` so preview and export always match pixel-for-pixel and preserve the source display color profile.
3. **Safe Redaction:**
   * Solid fill is the default redaction mode (blur and pixelate are optional with a safety warning).
   * Exported files contain only flattened pixels.
   * "Delete Original" replaces the stored base image and thumbnail in `HistoryStore` with the flattened redacted image after confirmation.
4. **Screen Recording Pipeline (`Capture/VideoRecorderEngine.swift`):**
   * Always filter `SCStream` video buffers for `SCFrameStatus.complete` and a non-nil `CVPixelBuffer` (never append `.idle`/`.started`/`.blank` buffers to `AVAssetWriter`).
   * Use `AVAssetWriterInputPixelBufferAdaptor`, enforce even video dimensions (`evenDimension`), and enforce strictly monotonic PTS >= `sessionStartPTS`.
   * System audio (`SCStreamOutputType.audio`) and microphone (`SCStreamOutputType.microphone`) are mixed into **one stereo 48 kHz AAC track** by `Capture/AudioMixer.swift`.
   * Pause/resume shifts both video and audio timestamps by the total paused duration (`TimestampShifter`) so there is no frozen gap.
   * Exclude QuickShot by application (`SCContentFilter(display:excludingApplications:exceptingWindows:)`) so the red border and floating REC/timer pill never appear in the recording.
5. **Permissions:**
   * **Screen Recording** (`CGPreflightScreenCaptureAccess`): prompted on first launch; handles mid-session revocation gracefully with a System Settings button.
   * **Microphone** (`AVCaptureDevice`): requested only when mic recording is enabled; requires `NSMicrophoneUsageDescription` in `Resources/Info.plist`.
   * **Accessibility** (`AXIsProcessTrusted`): requested only when switching Scrolling Capture to Auto-Scroll.
   * **Global Hotkeys** use Carbon `RegisterEventHotKey` + `InstallEventHandler(GetApplicationEventTarget(), ...)` — does **not** require Accessibility permission.
6. **Swift 6 Strict Concurrency:**
   * `SWIFT_VERSION: "6.0"` and `SWIFT_STRICT_CONCURRENCY: complete` are enabled in `project.yml`. Keep the build at 0 errors and 0 warnings.
7. **Offline Only:**
   * No network code, no analytics, no cloud uploads.

---

## 4. Project Structure

```text
QuickShot/
├── project.yml                         # XcodeGen spec (macOS 15.0+, Swift 6, Apple Dev signing)
├── README.md                           # This documentation & AI handoff guide
├── scripts/
│   └── install.sh                      # Builds signed Release & installs to /Applications/QuickShot.app
├── Resources/
│   ├── Info.plist                      # LSUIElement=true, NSMicrophoneUsageDescription
│   ├── QuickShot.entitlements          # com.apple.security.app-sandbox=false
│   └── Assets.xcassets/AppIcon.appiconset/
├── App/
│   ├── AppDelegate.swift               # Menu bar, activation policy, Welcome, Settings, History popover
│   ├── CaptureCoordinator.swift        # Orchestrates hotkeys -> capture -> overlay -> editor/preview + Toast HUD
│   ├── HotkeyManager.swift             # Carbon global hotkeys + registration conflict tracking
│   └── PermissionManager.swift         # Screen Recording, Microphone, Accessibility prompts & System Settings links
├── Capture/
│   ├── CoordinateSpace.swift           # Single source of truth for all coordinate conversions
│   ├── SelectionOverlayWindow.swift    # Frozen per-display overlay, crosshair, W×H badge, magnifier loupe, Window mode
│   ├── StillCaptureEngine.swift        # SCScreenshotManager (frozen displays, independent window, fullscreen, previous area)
│   ├── VideoRecorderEngine.swift       # Live SCStream -> AVAssetWriter (H.264/HEVC), border, floating REC/timer bar
│   ├── AudioMixer.swift                # Single-track system + mic PCM mixer & pause/resume TimestampShifter
│   ├── GIFExporter.swift               # MP4 -> looping GIF (ImageIO + optional ffmpeg palette), VideoTrimmer, Preview window
│   ├── ScrollingCaptureEngine.swift    # Manual & Auto-scroll capture loop, Esc stop monitors, floating HUD
│   └── FrameStitcher.swift             # vDSP grayscale overlap matching, sticky header/footer detection, stop detection
├── OCR/
│   ├── OCRService.swift                # Swappable OCR protocol (ready for future Bangla engine)
│   └── VisionOCRService.swift          # Offline Apple Vision VNRecognizeTextRequest (.accurate)
├── Overlay/
│   ├── QuickAccessPanel.swift          # Stacking non-activating corner cards, real temp PNG drag-and-drop, hover-pause timer
│   └── PinnedWindowManager.swift       # Frameless always-on-top pinned windows (scroll zoom, opacity, double-click close)
├── Editor/
│   ├── EditorWindow.swift              # SwiftUI editor shell, labeled toolbar, shortcuts, PNG/JPEG/Clipboard export, Delete Original
│   ├── AnnotationCanvasView.swift      # Interactive vector canvas, hit testing, resize handles, double-click text, UndoManager
│   ├── BackgroundInspectorView.swift   # Padding, auto-balance, corner radius, shadow, inset border, gradients/solid/image, ratios
│   └── ImageCompositor.swift           # Unified CoreGraphics + CoreImage renderer for preview & export
├── Storage/
│   ├── HistoryStore.swift              # ~/Library/Application Support/QuickShot/ persistence, size & age pruning, corrupt-safe load
│   └── SettingsStore.swift             # UserDefaults preferences, hotkeys, Launch at Login (SMAppService), temp drag cleanup
└── Tests/
    ├── CoordinateSpaceTests.swift      # 9 tests: 2x main + 1x left/right/above/below, clamping, round-trips
    ├── OCRAndHistoryTests.swift        # 4 tests: offline Vision OCR, blank image error, history reload/corrupt/age limits
    ├── AnnotationDocumentTests.swift   # 3 tests: step renumbering, Codable round-trip, UndoManager snapshots
    ├── ImageCompositorTests.swift      # 4 tests: solid redaction pixel destruction, crop, backgrounds/ratios, auto-balance
    ├── MediaAndRecordingTests.swift    # 4 tests: even dimensions, pause timestamp shifting, audio mixing, MP4 -> looping GIF
    └── FrameStitcherTests.swift        # 3 tests: known-offset stitching + sticky header/footer, blinking cursor stop, low-confidence reject
```

---

## 5. Default Keyboard Shortcuts

All shortcuts are customizable in **Settings** and intentionally avoid Apple's `⌘⇧3`, `⌘⇧4`, `⌘⇧5`:

| Action | Default Shortcut |
| :--- | :--- |
| Capture Area (press `Space` inside overlay for Window mode, `Esc` to cancel) | `⌃⇧4` |
| Capture Window | `⌃⇧5` |
| Capture Fullscreen | `⌃⇧3` |
| Capture Previous Area | `⌃⇧6` |
| Capture Text (OCR) | `⌃⇧O` |
| Record Screen (MP4 / GIF) | `⌃⇧V` |
| Scrolling Capture | `⌃⇧S` |

**Editor Shortcuts:** `V` Select · `A` Arrow · `L` Line · `R` Rect · `O` Ellipse · `T` Text (double-click to edit) · `H` Highlight · `N` Step Counter · `B` Redact · `C` Crop · `⌫` Delete selected · `⌘Z` / `⌘⇧Z` Undo / Redo · `⌘C` Copy · `⌘S` Export PNG.

---

## 6. What Has Been Built & Committed So Far

Every milestone was built, tested, and committed cleanly to git:

1. **Milestone 1 (`d232aac`) — Capture:** Menu bar agent, Carbon hotkeys, Screen Recording permissions, `CoordinateSpace` + tests, frozen multi-display overlay with crosshair/magnifier/window mode, area/window/fullscreen/previous-area capture, stacking Quick Access panel with real temp PNG drag-and-drop, and pinned windows.
2. **Milestone 2 (`ff863fa`) — OCR & History:** `OCRService` protocol + offline `VisionOCRService` (language correction off by default for code), direct OCR hotkey + toast HUD, `HistoryStore` under `~/Library/Application Support/QuickShot/` with size/age pruning & corrupt-file resilience, and menu bar History popover.
3. **Milestone 3a & 3b (`7fa3fbf`) — Editor, Export & Backgrounds:** Non-destructive annotation editor (select/move/resize, arrow, line, rect, ellipse, text, multiply highlighter, auto-renumbering step counters, solid-default redaction + optional blur/pixelate, non-destructive crop, snapshot `UndoManager`), "Delete Original", unified `ImageCompositor`, and Backgrounds/Framing inspector (padding, auto-balance, corner radius, shadow, inset border, gradients/solid/custom image, Auto/16:9/4:3/1:1).
4. **Milestone 4a & 4b (`e9c6e1e`, `bc500d4`, `fb37cc6`) — MP4 Recording, GIF & Trim:** Live `SCStream` → `AVAssetWriter` via `AVAssetWriterInputPixelBufferAdaptor`, `SCFrameStatus.complete` filtering, even dimensions, single-track system+mic `AudioMixer`, pause/resume `TimestampShifter`, live menu bar + floating **REC** indicator and timer, low-disk warning, clean finish on error/quit, ImageIO + optional `ffmpeg` looping GIF export with progress/cancel, and start/end trim preview window.
5. **Milestone 5a & 5b (`ff5b429`) — Manual & Auto Scrolling Capture:** `vDSP` grayscale `FrameStitcher` with sticky header & footer preservation, low-confidence rejection (with distinctiveness ratio check), blinking-cursor-tolerant end-of-page detection, Manual and Auto-Scroll (`CGEvent`) modes with Accessibility check and `Esc` stop monitors.
6. **UX Polish Pass (`eb9d323`) — Modern & Simple Usability:** First-launch Welcome guide, SF-Symbol menu bar with right-aligned shortcuts and 1-click System Audio/Mic toggles, auto-copy to clipboard, redesigned Quick Access card with "Drag to share" hover hint, labeled Editor tools + standard keyboard shortcuts + background-edit banner, Recording Preview file size + Reveal in Finder, Launch at Login (`SMAppService`), native `AppIcon.appiconset`, and `scripts/install.sh`.

---

## 7. Explicitly Out of Scope (Current Version)

* Keystroke overlay
* Curved arrows
* macOS wallpaper blur background
* Social media size presets
* Bangla OCR (protocol `OCRService` is ready when you want to add an engine later)
* Cloud upload or sharing links
* Selections spanning across multiple displays
