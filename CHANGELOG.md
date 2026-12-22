# Changelog

All notable changes to Weakup are documented here. The project follows [Keep a Changelog](https://keepachangelog.com/en/1.0.0/) and [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- **Closed-Lid Sleep Prevention** - Optional stronger sleep-prevention mode that uses `pmset -a disablesleep` so a Mac keeps running with the lid closed
  - One-time native administrator authorization installs a tightly scoped `sudoers.d` rule for only the two exact `pmset` commands
  - Records recovery intent before changing the system flag, restores it on stop or quit, and retries after a crash; Settings offers manual recovery if the automatic attempt fails
  - Settings show authorization, active, and error status, with an option to remove the authorization
- **Wi-Fi Auto-Connect** - Multiple labelled Wi-Fi rules with custom labels, minimum signal threshold (dBm), and automatic or notify-only modes
  - Add-network templates for Company / Home / Mobile Wi-Fi plus fully custom labels
  - Directed CoreWLAN scans for configured SSIDs only (no Location permission or nearby-network enumeration)
  - Optional per-profile password stored in the macOS Keychain; macOS-saved passwords can be used by leaving it blank
  - Notifications include a Connect action; failed joins cool down before retrying
  - **Add Current Wi-Fi** and the preset labels (Company / Home / Mobile) prefill the current SSID; the label field offers the same presets; an existing rule opens for editing instead of being duplicated
  - The editor shows the current signal strength for the SSID in the field next to the minimum-signal threshold
  - On macOS 15.6+ the redacted SSID can be prefilled from the preferred-network list only as a clearly marked, editable suggestion; it is never used for automatic switching or join verification
  - Pauses automatic switching if macOS hides or cannot determine the current connection, and does not try another network after an unverified join
  - One rule per SSID: duplicate adds/edits are rejected; SSID comparison is exact and case-sensitive

### Changed
- CI and release builds use Swift from the selected Xcode instead of requiring an exact toolchain match; local bundle builds still enforce the repository's minimum Swift version

## [1.1.0] - 2026-08-30

### Added
- **Turn Off Display** immediately switches off the display while keeping the Mac and background tasks running
- The new action is available from both the menu bar context menu and Settings
- First-use guidance explains how to wake the display and that password requirements follow macOS Lock Screen or device-management policy
- All new user-facing text is available in all eight supported languages

### Changed
- Existing active and timed keep-awake sessions continue without restarting when the display is turned off
- Power assertion lifecycle is now transactional, idempotent, and protected against concurrent state changes
- Display-sleep requests run asynchronously and report failures without blocking the interface

### Fixed
- Failed display-sleep requests now restore or retain power assertion handles for safe cleanup retries
- SwiftPM test runs now avoid initializing the system notification center in unsupported test-bundle contexts

## [1.0.3] - 2026-07-18

### Added
- Versioned source archive attached to each GitHub Release with its SHA-256 checksum
- New calm, professional app icon combining a soft power symbol with a sunrise

### Fixed
- Installation guidance now treats source builds as the only supported option until signed, notarized binaries are available
- Release automation no longer publishes unsigned DMG or ZIP artifacts
- Local build and formatting scripts now accept Swift 6.2.3 or later
- **Coverage Reporting** - Fixed Codecov showing incorrect 47% coverage by excluding UI code from Swift Package coverage statistics
  - Updated `codecov.yml` to ignore `Sources/Weakup/**` because the UI target is not exercised by the current SPM test job
  - Updated CI workflow to filter coverage reports to WeakupCore only
  - Added coverage generation script (`scripts/generate_coverage.sh`)
  - Updated documentation to explain coverage scope (`WeakupCore`: ~88%; UI test sources are not part of SPM coverage)
  - Actual business logic coverage is 87.73%, not 47%

## [1.0.2] - 2026-02-23

### Added
- Display-sleep prevention alongside idle-system-sleep prevention
- Swift 6.2.3 toolchain pinning for reproducible builds

### Changed
- Migrated unit and integration tests from XCTest to Swift Testing
- Improved preference isolation and test infrastructure
- Updated architecture, development, and testing documentation

## [1.0.1] - 2026-02-23

Maintenance release with versioning and release-workflow corrections.

## [1.0.0] - 2026-02-21

### Added

#### Core Features
- One-click sleep prevention toggle
- Menu bar app with no dock clutter (accessory app)
- Timer mode with preset durations:
  - 15 minutes
  - 30 minutes
  - 1 hour
  - 2 hours
  - 3 hours
- Custom timer duration (up to 24 hours)
- Visual status indicator (filled/empty icon)

#### User Interface
- Multiple icon styles:
  - Power (default)
  - Bolt
  - Coffee cup
  - Moon
  - Eye
- Dark/Light/System theme support
- Settings window with organized sections
- Display countdown timer in menu bar (optional)

#### Keyboard Shortcuts
- Global keyboard shortcut: Cmd + Ctrl + 0
- Customizable hotkey with recording interface
- Hotkey conflict detection

#### Localization
- Multi-language support (8 languages):
  - English
  - Chinese (Simplified)
  - Chinese (Traditional)
  - Japanese
  - Korean
  - French
  - German
  - Spanish
- In-app language switcher
- Real-time language switching without restart
- System language auto-detection on first launch

#### Notifications
- macOS notification when timer expires
- Notification actions: Restart timer, Dismiss
- Configurable notification preferences

#### Activity Tracking
- Session history with start/end times
- Statistics: today, this week, total, average
- Timer mode tracking per session

#### Preferences
- Sound feedback option (on/off)
- Launch at Login support
- All preferences persisted to UserDefaults

### Technical

#### Architecture
- Modular design with two targets:
  - WeakupCore (library): Business logic, view models, utilities
  - Weakup (executable): UI views, app lifecycle
- MVVM architecture pattern
- Singleton managers for global state

#### Frameworks
- SwiftUI for settings UI
- AppKit for menu bar and system integration
- IOKit for power management (IOPMAssertion)
- Carbon for keyboard event handling
- UserNotifications for system notifications
- ServiceManagement for login items

#### Build System
- Swift Package Manager
- Build script for app bundle creation
- CI/CD with GitHub Actions
- SwiftLint and SwiftFormat integration

#### Performance
- Memory: ~15-20 MB typical usage
- CPU: Negligible (event-driven)
- Battery: Minimal impact (native APIs)

### Security
- No network access required
- Minimal permissions (power management only)
- Local storage only (UserDefaults)
- No sensitive data collection

---

## Version History Summary

| Version | Date | Highlights |
|---------|------|------------|
| 1.1.0 | 2026-08-30 | Turn off the display while keeping the Mac running |
| 1.0.3 | 2026-07-18 | Release hardening, source archives, and new app icon |
| 1.0.2 | 2026-02-23 | Display sleep prevention and Swift Testing migration |
| 1.0.1 | 2026-02-23 | Release metadata maintenance |
| 1.0.0 | 2026-02-21 | Initial release with full feature set |

## Upgrade Notes

### From Pre-release to 1.0.0
- First stable release, no migration needed
- All preferences are stored fresh on first launch

## Known Issues

### v1.0.0
- Timer accuracy may drift slightly when system is under heavy load
- Some keyboard shortcuts may conflict with third-party apps

## Deprecation Notices

None at this time.

---

## Links

- [GitHub Repository](https://github.com/Zzzode/Weakup)
- [Issue Tracker](https://github.com/Zzzode/Weakup/issues)
- [Documentation](./docs/)
