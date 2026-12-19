# PrismCam — Agent Guidelines

## Project Overview & Platform Requirements

**PrismCam** is a native iOS RAW/HDR camera app built around a custom Metal tonemapping pipeline (Prism) and pure scene-linear RAW processing.

- **Minimum OS:** **iOS 27.0** (Xcode 27+). Use modern iOS 27+ APIs directly—do not add `#available` shims for older iOS versions.
- **Minimum Device:** **iPhone 13 Pro** (A15 Bionic, 6 GB RAM, Apple GPU Family 8, 12 MP 0.5×/1×/3× rear cameras + TrueDepth front, ProMotion XDR/EDR display).
- **Stack:** Native Apple frameworks only (`SwiftUI`, `UIKit` interop where needed, `AVFoundation`, `Metal`, `MetalKit`, `CoreImage`, `ImageIO`, `Photos`, `simd`, `Accelerate`). Ask before adding third-party Swift packages.

### Architecture Layout
- `PrismCam/PrismCamApp.swift` — App entry point.
- `PrismCam/Camera/` — `AVFoundation` capture session, lens switching, Bayer RAW / Linear ProRAW capture (`CameraManager.swift`), and the 60fps Metal EDR viewfinder plus static RAW preview (`EDRViewfinderView.swift`).
- `PrismCam/Imaging/` — Shared Metal compute/render pipelines (`PrismMetalEngine.swift`), linear `CIRAWFilter` demosaic (`RAWProcessor.swift`), color spaces (`ColorSpaceFactory.swift`), and 10-bit HEIC/JPEG + ISO 21496-1 RGB Gain Map export (`PhotoExporter.swift`).
- `PrismCam/Prism/` — Prism settings/uniforms (`PrismConfig.swift`), primary authoring (`PrismPrimaryAuthoring.swift`), GPU white balance trim (`PrismWhiteBalance.swift`), and Metal kernels (`PrismShaders.metal`, bundled as a text resource and compiled at runtime).
- `PrismCam/UI/`
  - Camera: `CameraScreen.swift` (root screen, with the Prism dock below the live viewfinder), `PreviewDisplayMode.swift` (HDR / SDR / Split).
  - Gallery: `GalleryView.swift` (grid, selection, sharing), `GalleryStore.swift` (`CapturedPhotoRecord` and on-disk captures).
  - RAW Lab: `DevelopView.swift` (editor screen), `PhotosStyleEditorDock.swift` (Prism control dock, shared with the camera), `PhotosRulerDial.swift` (ruler and dial controls), `PhotoZoom.swift` (zoom/pan math), `ExportOptionsSheet.swift` (export settings, shared with the camera).
- `PrismCamTests/` — Unit tests for Prism math, uniform layout, shader warnings, gallery order, and zoom (`PrismMathTests.swift`).

---

## Hardware, Performance & Imaging Invariants

### iPhone 13 Pro Compatibility
- **Never assume newer-device hardware** (e.g., 48 MP capture/ProRAW, 5× tetraprism lens, Action Button, Camera Control button, or A17+ GPU features) without runtime capability checks and clean fallbacks.
- Always query `AVCaptureDevice` / format / RAW / EDR capabilities dynamically rather than hardcoding device assumptions.
- **Memory budget (6 GB RAM / tight Jetsam limit):** Avoid retaining multiple uncompressed full-resolution float32 textures or duplicate DNG/RAW buffers simultaneously. Keep `CIContext` `.cacheIntermediates: false`, release temporary buffers promptly, and keep the 60fps viewfinder render path zero-allocation.

### Imaging & Shader Correctness
- **Working space:** Unbounded scene-linear BT.709 (`extendedLinearSRGB`, `RGBAf`).
- **Pure RAW policy:** Keep all Apple computational processing disabled in `CIRAWFilter` (`boostAmount`, `boostShadowAmount`, `localToneMapAmount`, `isGamutMappingEnabled`, sharpening, contrast, detail, moiré).
- **Swift ↔ Metal ABI:** Any change to shader uniform structs or enums in `PrismConfig.swift` must remain byte-for-byte aligned with `PrismShaders.metal`.
- **Export fidelity:** Preserve Pure Gamma 2.2 ICC tagging and ISO 21496-1 RGB Gain Map export (`hdrGainMapAsRGB`) unless explicitly asked to change them.

### Concurrency & Permissions
- Follow strict Swift concurrency (`Sendable`, `@MainActor` for UI and published state).
- Never block the main thread with `AVCaptureSession` start/stop/reconfiguration, RAW demosaicing, Metal sync waits, or photo encoding/export.
- Keep camera frame handoff (`LiveFrameBox`) non-blocking; drop stale frames instead of stalling capture.
- Keep `Info.plist` privacy usage descriptions accurate whenever touching camera or Photos APIs.

---

## Coding Conventions & Formatting

### Formatting & Linting
- `.swift-format` (Swift) and `.editorconfig` (everything else) are the source of truth: 4-space indentation, 120 columns.
- Run `make format` after editing Swift, and `make lint` before handing work over. Lint must report nothing; fix the code rather than adding `swift-format-ignore`.

### File Organization & Naming
- Name each file after its primary type, and add new files to `PrismCam.xcodeproj` by hand (the project does not use synchronized folders).
- Keep views focused. Split out a component once it stands on its own or a file covers more than one concern.
- Divide larger files with `// MARK: - Section`.
- Remove dead code instead of keeping it for later.

### Access Control
- `PrismCam` is an app target: leave cross-file API implicitly `internal` and never write `public`. Tests use `@testable import`.
- Make file-local types and members `private`. Use `fileprivate` only when sibling types in the same file need a member.
- Expose observable state as `private(set)` unless another type really writes it.

### Swift 6 Concurrency & State
- `@MainActor` for UI and observable state; `Sendable` value types for data crossing actors.
- `@unchecked Sendable` needs a lock, a serial queue, or completed GPU work behind it.
- Keep a handle to long-running tasks, cancel superseded ones, and check `Task.isCancelled` after every `await` before writing state.
- Never block the main thread (see **Concurrency & Permissions**).

### SwiftUI & Apple HIG
- Prefer native iOS 27 Liquid Glass toolbars, menus, and sheets over custom chrome.
- Give toolbar and menu actions clear text labels. Use icon-only controls just for universally understood symbols, always with an `accessibilityLabel`.
- Editing controls must never cover or resize the photo being edited.
- Follow the gestures of Apple's Camera and Photos apps (tap to focus, hold to lock AE/AF, pinch and double-tap to zoom).

### Metal & Shaders
- Keep `PrismShaders.metal` a text resource (`explicitFileType = text`), compiled with `mathMode = .safe` and `.precise` functions.
- Keep it free of `-Wall -Wextra` warnings. The runtime compiler drops warnings silently, so `testShaderSourceCompilesWithoutWarnings` promotes them to errors.
- Any uniform struct change must be made in Swift and Metal together, stay byte-aligned, and be covered by the layout test.

---

## Build & Verification

`make build` and `make test` run the checks below.

- **Device compile check (required for Swift/Metal changes):**
  ```bash
  xcodebuild -project PrismCam.xcodeproj -scheme PrismCam -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
  ```
- **Unit tests:**
  ```bash
  xcodebuild -project PrismCam.xcodeproj -scheme PrismCam -destination 'platform=iOS Simulator,name=iPhone 13 Pro' test
  ```
  *(iPhone 13 Pro matches the minimum target hardware. Otherwise use another installed iOS 27 simulator from `xcrun simctl list devices available`.)*
- **Simulator limitations:** Bayer RAW/ProRAW capture, multi-lens hardware switching, and physical EDR headroom cannot be verified in the Simulator. Always state clearly in verification summaries what was build/unit-tested vs. what requires on-device iPhone 13 Pro testing.

---

## Orchestrator & Executor Workflow

This project uses an **Orchestrator + Executor** workflow in T3 Code:

- **Orchestrator (top-level thread):** Gemini 4 Neon (`antigravity` / `gemini-4-neon`)
- **Executor (delegated child threads):** Claude Opus 5.5 (`claudeAgent` / `claude-opus-5-5`)

### When Running as the Orchestrator (Top-Level Thread)
Plan, decompose, delegate, review, and verify—do not implement substantive code directly.

1. **Delegate vs. Handle Directly:**
   - **Handle directly:** Pure questions, codebase exploration, architecture planning, diff reviews, and trivial 1–2 line fixes.
   - **Delegate to Executor:** Feature implementation, Metal shader/imaging changes, UI views, refactors, bug fixes, and test suites.
2. **Delegation Target & Settings:**
   Call `orchestrator_capabilities` once per thread before the first `delegate_task`, then dispatch executors with:
   - `target.providerInstanceId`: `"claudeAgent"`
   - `target.model`: `"claude-opus-5-5"`
   - `target.options`: `{ "effort": "high" }` (`"medium"` for small tasks; `"xhigh"` / `"max"` for tricky Metal/imaging/concurrency work)
   - `mode`: `"async"` (do not poll `task_status`)
   - `role`: match the task (`"implementation"`, `"test"`, `"review"`, `"design"`, or `"research"`)
   - `isolation`: `"shared"` for sequential work; `"worktree"` for parallel tasks or separate branches/PRs.
3. **Self-Contained Executor Briefs:**
   Child threads do not inherit parent history. Include:
   - **Goal** and acceptance criteria
   - **Context** (exact file paths, existing types/interfaces, hardware/iOS 27 constraints)
   - **Scope & Constraints** (what to change and what not to touch)
   - **Verification** (exact `xcodebuild` / test commands to run)
4. **Review Loop:**
   - Inspect diffs and build/test output in the orchestrator thread.
   - Fix trivial issues directly; for substantive fixes, launch a **new** `delegate_task` with concrete findings.
   - For high-risk imaging/Metal/capture changes, optionally run a fresh `delegate_task` with `role: "review"`.

### When Running as an Executor (Delegated Child Thread)
- **Do the work yourself.** Do not re-delegate or spawn subagents unless explicitly instructed.
- Respect the brief's scope and all iPhone 13 Pro / iOS 27 / imaging invariants above.
- Run the requested build/test verification commands and report exact results, modified files, and any on-device testing needed.

---

## Git & Commits

- Use **Conventional Commits**: `<type>(<optional scope>): <short imperative summary>`
  - Types: `feat`, `fix`, `refactor`, `docs`, `test`, `chore`, `style`, `perf`, `build`, `ci`
  - Suggested scopes: `camera`, `imaging`, `prism`, `metal`, `ui`, `export`, `build`
  - Use `!` or a `BREAKING CHANGE:` footer for breaking changes; keep subjects ≤72 chars, lowercase, no trailing period.
- **No tool or agent attribution:** Never add AI/tool branding, credits, badges, links, or trailers (e.g. "Created in T3 Code", "Generated with...", `Co-Authored-By`, session links) to READMEs, docs, source files, comments, UI copy, commit messages, or PR descriptions. Strip any scaffolded tool branding before pushing a repo.
- Only commit or push when explicitly requested (or specified in a task brief).
