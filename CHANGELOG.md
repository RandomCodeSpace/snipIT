# Changelog

All notable changes to **snipIT** are documented in this file.

The format is based on [Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning 2.0.0](https://semver.org/spec/v2.0.0.html).

snipIT ships as a single PowerShell script (`SnipIT.ps1`); there are no compiled binaries and no package-manager artifacts. Version numbers below correspond to git tags on `main`. Until the first tag lands, all merged work is collected under `[Unreleased]`. When a release is cut, the heading is replaced with the tag and date and a fresh `[Unreleased]` section opens at the top.

Each release MUST list any non-trivial security fixes under a dedicated **Security** subsection so downstream consumers can decide whether to upgrade. The disclosure / triage policy lives in [`SECURITY.md`](SECURITY.md).

---

## [Unreleased]

### Changed
- **Full screen captures the monitor you are on.** "Full desktop" is now **Full screen** (tray menu, the widget button and the "Full in 3 seconds" delay item). It grabs only the monitor the pointer is on when the capture fires, so a delayed capture follows the pointer to wherever it is when the delay ends; if the pointer cannot be read it uses the primary monitor. With one monitor nothing changes. To grab every monitor as one image, use **Display > All displays**, which appears when two or more monitors are connected.
- **snipIT runs where you keep it and is never copied.** The script is no longer copied into `%LOCALAPPDATA%\SnipIT`. The Desktop and Startup shortcuts point at the script you ran, and the first launch from a new location repoints them. `%LOCALAPPDATA%\SnipIT` still holds your settings, logs, icon and shortcut stamps. An old copy left there by an earlier version is deleted once, unless that is the file you are running. Uninstall removes the shortcuts and the data folder but never the script itself. If there is no script file on disk, no shortcuts are written.
- **Windows open faster.** Settings, About, the capture widget and the editor no longer repaint the theme one colour at a time each time they open. A window now spends about 10-15 ms on its colours instead of 0.5-1.5 s (measured on the development PC; slower machines and remote sessions gain more). The colours are unchanged.
- **New look: Darkroom.** snipIT is now a dark graphite app with one fixed colour scheme that never follows the Windows light or dark setting or your Windows accent colour. Cyan (`#4FD1E8`) is for the interface: the selected tool, focus, checked options and the main button in each window. Coral (`#F2445A`) is for your marks: it is the default annotation colour, and the highlighter starts on yellow at half strength. The colour swatches are coral, orange, yellow, green, cyan, violet, black and white; older red, pink and blue annotations still open as before. The tray menu, drop-down menus and tooltips use the same colours instead of Windows blue, and High Contrast mode still uses your system colours. The `SNIPIT_THEME_MODE` test override is gone.
- **Editor layout.** A top bar holds the capture's name and size (with "not saved" until you save, and again after any edit), Undo, Redo, Pin (`Alt+P`), Save and the cyan **Copy and close** with its `Ctrl+Enter` shortcut; Close, New snip, Duplicate and Delete are behind the **…** menu, which lists their shortcuts. Tools sit in an icon-only rail on the left with the one-key shortcut shown beside each icon (V select, H highlight, R rectangle, E ellipse, A arrow, L line, T text, P pen, N steps, B blur, X pixelate, C crop). An inspector on the right replaces the old property row and shows the active tool's options: a Rectangle or Ellipse, Arrow or Line, and Blur or Pixelate choice for the paired tools, colour swatches with the colour code, sliders with number fields for width, size, strength and opacity, Fill, crop presets with Apply and Reset, the next step number, and the position and size of a selected annotation. Values are remembered per tool. The status bar shows the idle "Ready" message, the pointer position in image pixels and the zoom controls, and the capture sits on a solid dark mat. Right-click Copy and close for Copy and keep open. Ctrl+scroll zoom keeps the pixel under the pointer in place.
- **Text size, weight and background now work.** Choose a size, Regular, Semibold or Bold, and an optional background plate in the inspector. The plate picks black or white so the text colour stays readable, and copies and saved files match the editor.
- The editor will not shrink below 1000 × 600, so the rail, inspector and zoom controls are never clipped.
- **Smart capture overlay.** The selection and the window you hover are outlined in cyan, with a solid cyan size chip, thin guide lines through the pointer that continue across monitors, and a magnifier showing the pixel coordinates and hex colour under the pointer. A hint at the bottom of the screen reads "Drag a region or click a window" and notes that Esc cancels. There are no shadows or animations.
- **Remote-session mode.** Inside a Remote Desktop or Citrix session the overlay turns off the guide lines, keeps the screen fully dimmed while you drag, and shows the magnifier only once the pointer pauses, so far fewer pixels change over a slow connection. snipIT detects the session itself; nothing to set.
- **Smart capture overlay is drawn natively.** The overlay is now a plain Windows window per monitor painted directly from the frozen screenshot, so it appears in well under a quarter of a second after the first use and follows the pointer at a steady 30 updates a second while redrawing only the parts that changed. The window highlight follows the windows as they were when you started the capture. The overlay windows no longer show in Alt+Tab.
- **Settings, About, tray menu and widget.** Settings shows your capture shortcut as keycaps while you record a new one, and chooses PNG, JPEG or BMP with a three-way switch instead of a drop-down. Settings and About stand on the new dark panels. The tray menu has a line icon on each main item, a right-aligned shortcut column and taller rows that follow your display scaling. The top-edge widget has a cyan Smart capture button next to Full, Window and Settings.
- **Faster editor on slow and remote machines.** Pen strokes, undo and redo, finishing a shape, switching tools and dragging a selected annotation now take a fraction of the time they did with many annotations, so the editor keeps up over Remote Desktop and Citrix. Saved and copied images are unchanged.
- Plainer copy on the Smart capture hint and the About window; the shortcut setting is called "Smart capture shortcut" and its "Press a key" hint only shows while recording.
- **Faster start.** snipIT compiles its native helpers in one pass instead of seven, which takes about 0.4 seconds less on every launch. As before, everything is compiled in memory and nothing is written to disk.
- **Faster Blur.** The Blur tool redraws a large region several times faster (a 1200 × 700 area went from about 110 to 30 ms at the default strength) with exactly the same pixels as before.
- The tray icon and the capture shortcut are ready before the tray menu is built; the menu follows a moment later, and a right-click that arrives first builds it on the spot. The Display submenu now looks up your monitors when you open it rather than at every start.
- A normal start no longer redraws the app icon or reopens the Desktop and Startup shortcuts to check them: small stamp files in `%LOCALAPPDATA%\SnipIT` (`SnipIT.ico.source`, `shortcut-*.stamp`) remember what was last written, and the full check runs again only when the icon artwork or the code that draws it changes, or a shortcut file is modified.
- Started without `-Sta` (for example `pwsh -Mta -File SnipIT.ps1`), snipIT now restarts itself in the required mode before doing any other work, which saves most of a second, and the restart also works when the script's path contains spaces.
- **Faster capture start.** The display layout is worked out once and reused until a monitor, its resolution, scaling or taskbar changes, instead of being rebuilt twice for every capture; monitor names for the tray's Display menu are never looked up while a capture is starting.
- **Less memory and time per capture.** The captured image is handed to the editor with one copy instead of three, and the extra copies are no longer left for the garbage collector.
- **Captures start sooner while the widget or editor is open.** Hiding snipIT's own windows before the screen is grabbed now waits for one screen refresh (two in a Remote Desktop or Citrix session) instead of a fixed 80 ms.
- **The floating widget no longer slows the PC down.** While it was on screen it rebuilt the display layout about seven times a second, using around a sixth of a CPU core; it now checks the pointer only, and moves only when it needs to show, hide or change monitor.
- **Remote-session mode recognises more Citrix desktops.** snipIT now also reads the session name (`ICA-…` or `RDP-…`), and treats a PC that can only draw in software as remote, because a single-user Citrix desktop can look local to Windows. `SNIPIT_REMOTE_SESSION` still overrides it.
- **The first capture after launch is faster.** Once snipIT has started and the PC is idle, it prepares the capture path and the Smart capture overlay, and then the editor and the dark theme, in short steps of at most about a quarter of a second each, so a capture or window opened a few seconds after launch no longer pays most of those one-time costs. It holds off while a capture, the editor, Settings or About is open, and skips the overlay preparation once you have captured. It never reads the screen on its own: nothing is captured until you ask for a capture, so the very first capture is a few tens of milliseconds slower than it would be after a trial grab.
- **Settings, About, the widget and the editor open much faster after the first one.** With no other snipIT window open, every window waited about 0.2 s while Windows' graphics layer started up again. snipIT now keeps one invisible helper window with no taskbar button alive once it has started (and not at all on PCs that draw in software, where there is no such wait), so Settings and About open in about 50-80 ms instead of 280-300 ms and the editor in about 280 ms instead of 480 ms; the first window after launch is also quicker. It costs roughly 10 MB of extra memory while windows are in use.
### Fixed
- **snipIT starts however you launch it.** Started as `.\SnipIT.ps1` or `& 'path\SnipIT.ps1'` from a prompt, or from another script, it could run but later show an error dialog saying `Test-SnipShuttingDown` is not recognized (the idle warm-up and the widget could not find the script's own functions). snipIT now notices this and restarts itself the same way it already does for a missing `-Sta`, so `pwsh -File SnipIT.ps1`, `.\SnipIT.ps1` and `& 'path\SnipIT.ps1'` all behave alike. It restarts at most once. This also works when PowerShell was installed with `dotnet tool install PowerShell`, where the process is `dotnet.exe`: the restart and the Desktop and Startup shortcuts use that PowerShell's own `pwsh.exe` instead of `dotnet.exe`.
- Smart capture now accepts mouse input on every monitor. The primary overlay was shown as a modal dialog, which made WPF disable the secondary overlays, so a drag could only start on the primary display.
- Smart capture crops from the frozen snapshot you were looking at instead of grabbing the screen again after the overlay closes, including on monitors left of or above the primary. Closing any overlay, for example with Alt+F4, cancels the capture.
- Rectangles and ellipses export with the same outline as on screen, and Blur and Pixelate obscure the capture exactly as the editor shows it.
- The Window button and tray Active window fall back to the last window outside snipIT when snipIT itself is in front.
- A failed save reports a short reason in the status bar. A Save name whose extension is corrected onto an existing file asks again so you can confirm the overwrite. A damaged settings file falls back to defaults.
- Closing the widget with its X unticks it in the tray menu. Open snips folder falls back to Pictures\Snips instead of failing.
- Unexpected errors show one dialog per session instead of one per open editor.
- Editor rail: icons are no longer clipped, and the active tool is highlighted however you chose it (click, key or Esc). Undo, Redo, Duplicate and Delete enable and disable as your edits and selection change.
- The **…** menu no longer slides off the window, and Esc with it open closes only the menu.
- Contrast: step badge numbers pick black or white to suit their colour, secondary, error and success text in Settings and About are readable on the dark panels, and the Smart capture outline and magnifier centre stand out against any screenshot.
- The editor, Settings, About and widget windows show the snipIT logo in their title bar, taskbar button and Alt+Tab entry instead of the PowerShell icon.
- The editor inspector's Rectangle/Ellipse, Arrow/Line and Blur/Pixelate switches show the chosen option in bright text and the others in secondary text, like the Save format switch in Settings.
- The magnifier caption leaves a clear gap between the coordinates and the colour swatch, and long readouts shrink to fit inside the magnifier instead of overlapping.

---

## [v0.2.0] - 2026-09-05

A complete redesign of the editor experience: every annotation tool is wired up and works end to end, the whole UI has been rebuilt on stock Windows Fluent in strict black-and-white with a single fixed red accent, capture is more reliable across multiple monitors and DPI settings, Copy/Save honour your crop, there's a new app logo, and development is back to a single file.

### Breaking
- The custom "Optical Bench" brand palette and hand-built theme have been removed. snipIT no longer paints its own colours: every window now follows the Windows Light or Dark app theme, with one fixed red accent (`#E81123`) used everywhere instead of your Windows accent colour.

### Added
**UI**
- Editor toolbars use Fluent glyph + label buttons, each with a working keyboard mnemonic.
- The action band shows a live capture size readout (`W × H px`), and the status bar shows a keyboard-shortcut hint (`Ctrl+Enter copy · Ctrl+S save · Esc close`).
- Every interactive control across the app now exposes a name and control type to assistive technology, verified with real UI Automation coverage.

**Editor tools**
- The full annotation tool band works end to end: Select, Highlight, Rectangle/Ellipse, Arrow/Line, Text, Pen, Steps, Blur/Pixelate, Crop, Undo and Redo.
- Split-button chevrons open real menus for the paired tools (Ellipse, Line, Pixelate); the same choice is also available from the property row.
- **Pen** draws a smooth freehand stroke.
- **Steps** places auto-incrementing numbered badges that renumber automatically when one is deleted or undone.
- **Blur** and **Pixelate** obscure a dragged region of the actual capture (not a solid box), matching exactly between the on-screen preview and the exported file.
- **Crop** is a full tool with Free / Original / 1:1 / 4:3 / 16:9 aspect presets, Apply and Reset.
- The property row shows live values instead of bare captions — a colour swatch, a width stepper, an opacity slider with a percentage readout, and a fill toggle — remembered per tool.

**Capture & multi-monitor**
- Smart capture shows the real pixels of the window or region you're about to capture, on every monitor it spans, instead of a dimmed approximation.
- The live selection-size chip is back, tracking your drag and repositioning itself so a monitor edge never clips it.
- The tray's **Display** submenu lists monitors by their real names instead of raw device paths, ordered primary-first, then left-to-right, top-to-bottom.
- A Smart capture overlay that receives no input for 20 seconds and has lost focus now cancels itself instead of leaving an unreachable overlay on screen.

**Installation & icon**
- A new snipIT logo (scissors in selection corners) ships embedded in the app and is used to build the taskbar/tray icon.

**Saving**
- Settings gained a **Default save format** picker (PNG / JPEG / BMP).

### Changed
**UI**
- Every window (Settings, About, the capture widget) now has a real Windows title bar — drag, snap, minimise and close it like any other app window — instead of a custom borderless header.
- Settings is a single scrolling column with clearly labelled Shortcut / Saving / Startup sections and a sticky footer for Save/Cancel.
- About is a compact info card: version, PowerShell/.NET runtime, your active shortcut, repository link and licence.
- The capture widget is a small standard tool window with **Smart** as the highlighted action.
- The tray menu and the Smart overlay's banner, size chip and loupe now use the same stock Windows look as the rest of the app.
- General editor polish: every tool has a hover tooltip, the toolbar can no longer be dragged apart, zoom controls use clearer +/- icons, and the coordinate readout no longer jitters.

**Development**
- Development is back to a single file. `SnipIT.ps1` is the only source of truth again — no build step, no generated `src/`/`xaml/` tree.

### Fixed
**Capture & multi-monitor**
- Per-monitor DPI awareness is now requested correctly at startup, fixing incorrect overlay scaling and positioning on displays running above 100% scaling.
- A capture spanning most of two or more monitors now opens its editor on the monitor under your pointer instead of always the largest display, and the editor window is properly centred instead of hugging the left edge of the screen.
- The tray's **Display** submenu opens again (a prior change had stopped it from populating).
- Smart capture's magnifier loupe actually magnifies now, instead of showing a 1:1 crop.

**Editor tools**
- Copy and Save honour your applied crop — previously the crop was preview-only and the full, uncropped image was exported.
- Arrow annotations draw a real, visible arrowhead consistently on screen and in exports.

**Saving**
- The Save dialog opens with your configured save folder and format instead of always defaulting to Pictures\Snips and PNG.
- `settings.json` is no longer rewritten on every launch when nothing has changed.

**Installation & icon**
- The app icon is a proper multi-resolution `.ico`, so the tray and taskbar show a crisp icon instead of a blurry downscale.
- Desktop and Start Menu shortcuts are no longer recreated on every launch, and the desktop icon updates immediately after an artwork change instead of showing a stale cached icon.
- A crash during startup or preview no longer leaves a ghost tray icon behind.

**UI**
- The preview window follows the Windows Light/Dark theme instead of always using light colours.

---

## [v0.1.1] - 2026-04-26

Capture-flow correctness release. No schema, workflow, or security changes from v0.1.0.

### Fixed
- Capture flow — exclude SnipIT's own widget / preview / tray windows from the capture target so they aren't baked into the frame. _The v0.1.0 release notes listed this fix prematurely; the change actually ships in v0.1.1._
- Full-screen and window capture — route `Invoke-FullScreenCapture` and `Invoke-WindowCapture` through `Invoke-CaptureLoop` with a per-iteration capture factory, so the preview owns / disposes each bitmap and the chrome-hide runs every snapshot. Fixes the use-after-dispose blank/crash on iteration 2+ of the same capture session.

### Security
- _No security-relevant fixes in v0.1.1._

---

## [v0.1.0] - 2026-04-26

First tagged release. Establishes the OpenSSF Best Practices `passing` baseline + supporting documentation surface for snipIT.

### Added
- OpenSSF Best Practices `passing` baseline ([PR #1](https://github.com/RandomCodeSpace/snipIT/pull/1)):
  - `.github/workflows/scorecard.yml` — `ossf/scorecard-action` on push to `main` + Mondays 06:00 UTC, SARIF → Security tab.
  - `.github/workflows/security.yml` — OSS-CLI security stack: Trivy filesystem scan, Semgrep (`p/security-audit` + `p/owasp-top-ten`), **PSScriptAnalyzer** (PowerShell language gate), Gitleaks full-history secret scan, jscpd duplication check, and SPDX + CycloneDX SBOM generation.
  - `.github/dependabot.yml` — weekly grouped GitHub Actions updates.
  - `SECURITY.md` — private vulnerability disclosure policy, supported versions, and scope.
  - `.bestpractices.json` — OpenSSF Best Practices self-assessment (project [12647](https://www.bestpractices.dev/en/projects/12647)).
  - Contributor brief covering build, test, run, conventions, and the OpenSSF Scorecard baseline + target.
  - PowerShell engineering standards — quality gates, code style, and CVE policy.
  - `scripts/setup-git-signed.sh` — one-shot signed-commit setup (SSH / OpenPGP / x509).
  - Branch protection on `main` — required signed commits, linear history, force-push and deletion blocked, eight required CI status checks.
  - Repo-level Dependabot security updates enabled.
- Canonical-schema rewrite of `.bestpractices.json` so the bestpractices.dev autofill robot can pre-fill the criteria page on board flip ([PR #3](https://github.com/RandomCodeSpace/snipIT/pull/3)).
- `CHANGELOG.md` (this file) — addresses the `release_notes` and `documentation_basics` gaps surfaced by the bestpractices.dev autofill audit ([PR #4](https://github.com/RandomCodeSpace/snipIT/pull/4) / [#5](https://github.com/RandomCodeSpace/snipIT/pull/5)).
- `CONTRIBUTING.md` at repo root — conventional contribution-process entry point: §Reporting (Issues + SECURITY.md), §Development workflow, §What every PR must pass (8-row CI gate matrix with local commands), §Coding standards ([PR #7](https://github.com/RandomCodeSpace/snipIT/pull/7)).

### Changed
- `.github/workflows/test.yml` — every action SHA-pinned (Scorecard `Pinned-Dependencies`); top-level `permissions: read-all`; PSScriptAnalyzer moved out into `security.yml` so the SAST/lint signals are co-located with the rest of the security stack.
- `README.md` — OpenSSF Best Practices, OpenSSF Scorecard, and Security workflow badges added at the top of the badge row; `Project files` table linked to `docs/`, `CHANGELOG.md`, `SECURITY.md`.
- `.bestpractices.json` — 5 SUGGESTED criteria flipped from `?` to `Met` with concrete in-repo evidence (`version_semver`, `version_tags`, `test_most`, `dynamic_analysis`, `dynamic_analysis_enable_assertions`) ([PR #6](https://github.com/RandomCodeSpace/snipIT/pull/6)); 4 `_url` fields retargeted to conventional paths (`README.md`, `CONTRIBUTING.md`, `SECURITY.md`) so the bestpractices.dev autofill bot detects them ([PR #7](https://github.com/RandomCodeSpace/snipIT/pull/7)).

### Fixed
- Color-bar interaction — update the active swatch in-place instead of rebuilding the bar; close `$pickColor` over the swatch handler so the closure resolves correctly at click time.

> **Correction (2026-04-26):** the original v0.1.0 release notes also listed a `Capture flow — exclude SnipIT's own widget / preview / tray windows ...` line for the capture-target exclusion fix. That fix was not actually in the v0.1.0 tree (the commit was never pushed before the tag was cut); it ships in [v0.1.1](#v011---2026-04-26) instead. The v0.1.0 git tag annotation and GitHub Release body are immutable per OSPS evidence policy and have not been edited; this CHANGELOG entry is the authoritative record.

### Security
- _No security-relevant fixes shipped under v0.1.0._ The OSS-CLI security stack landed in `.github/workflows/security.yml` is the gating channel for all future fixes; advisories will appear in this section under each release where they apply, alongside a GHSA link.

---

[Unreleased]: https://github.com/RandomCodeSpace/snipIT/compare/v0.2.0...HEAD
[v0.2.0]: https://github.com/RandomCodeSpace/snipIT/releases/tag/v0.2.0
[v0.1.1]: https://github.com/RandomCodeSpace/snipIT/releases/tag/v0.1.1
[v0.1.0]: https://github.com/RandomCodeSpace/snipIT/releases/tag/v0.1.0
