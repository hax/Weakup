# Privacy Policy

**Last updated:** December 2026

## Overview

Weakup is designed with privacy as a core principle. This document explains what data Weakup collects, stores, and how it is used.

## Data Collection

### What We Collect

**Nothing.**

Weakup does not collect, transmit, or share any personal data. The application
does not communicate with any external servers. It does use the local Wi-Fi
hardware and macOS network configuration to perform the actions you configure
(directed scans for saved SSIDs, reading the current SSID, and joining a saved
network).

### What We Store Locally

Weakup stores minimal data on your device:

| Data | Location | Purpose |
|------|----------|---------|
| Language preference | UserDefaults | Remember your selected language |
| App preferences, timer settings, and activity history | UserDefaults | Remember your Weakup settings and local session history |
| Wi-Fi auto-connect profiles (label, SSID, signal threshold, network type, mode, enabled) | UserDefaults | Know which networks to look for and how to react |
| Optional Wi-Fi passwords | macOS Keychain (`com.weakup.app.wifi`) | Join a configured network automatically |
| Closed-lid sleep preference | UserDefaults | Remember whether to apply the system sleep flag |
| Closed-lid sleep recovery marker | `~/Library/Application Support/Weakup/closed-lid-recovery` | Retry restoration of the system sleep flag after a crash |
| Administrator permission for `pmset` | `/etc/sudoers.d/weakup-disablesleep-<uid>` | Let the current user toggle `disablesleep` without asking each time |

This data is stored locally and is never transmitted anywhere. Wi-Fi passwords are
stored only in the macOS Keychain, never in UserDefaults or logs. Weakup scans
only for SSIDs that you explicitly add; it does not enumerate nearby SSIDs and
does not request Location access. It also reads the SSID of the network the Mac
is currently joined to (which may be any network) to decide whether a join is
needed and to verify the result.

## Network Access

Weakup does not:
- Connect to remote servers on the internet
- Send analytics or telemetry
- Check for updates automatically
- Communicate with any servers

The Wi-Fi auto-connect feature talks only to the local Wi-Fi interface through
CoreWLAN and to macOS's `networksetup` tool. It scans only for SSIDs you
configured. No network data is uploaded or shared.

## System Access

Weakup requires access to:

### Power Management (IOKit)

- **What:** Ability to create power assertions
- **Why:** To prevent your Mac from sleeping
- **How:** Uses Apple's IOPMAssertion API
- **Data:** No user data is accessed

### Menu Bar (AppKit)

- **What:** Display icon in menu bar
- **Why:** Provide user interface
- **How:** Standard macOS APIs
- **Data:** No user data is accessed

### Keyboard Events (Carbon)

- **What:** Monitor keyboard shortcuts
- **Why:** Enable global hotkey (Cmd+Ctrl+0)
- **How:** Local event monitoring only
- **Data:** No keystrokes are recorded or stored

### Wi-Fi (CoreWLAN, networksetup)

- **What:** Directed scans for configured SSIDs, reading the current SSID, and joining a configured network
- **Why:** The opt-in Wi-Fi auto-connect feature
- **How:** `scanForNetworks(withSSID:)` only for saved SSIDs; `networksetup -setairportnetwork` to join; current SSID read with `networksetup -getairportnetwork`. If macOS redacts the name, Weakup checks the link with `ipconfig getsummary` and reads the known-network list with `networksetup -listpreferredwirelessnetworks`, offering its first entry as an unconfirmed suggestion in the "Add Current Wi-Fi" editor only.
- **Data:** Configured SSIDs and their signal readings, the currently associated SSID (which may not be configured), the link status, and the preferred-network name list are read on-device. No nearby networks are enumerated and no Location permission is requested.
- **Note:** A Wi-Fi password you supply is passed to the local `networksetup` process for the duration of the join. Leave the password empty to let macOS use a credential it already saved in its own Keychain.

### Administrator Authorization (`pmset`)

- **What:** A one-time native macOS administrator dialog
- **Why:** Enable/restore the closed-lid sleep mode (`pmset -a disablesleep 0|1`)
- **How:** Installs a tightly scoped per-user `/etc/sudoers.d/weakup-disablesleep-<uid>` rule for exactly those two `pmset` commands
- **Data:** Your password is handled by macOS and is never read or stored by Weakup. The rule can be removed from the settings UI.

## Data Storage

### UserDefaults

Weakup stores preferences (language, appearance, timer, shortcut, notifications,
feature toggles), activity history, and Wi-Fi profile metadata locally in its
own preferences domain (`com.weakup.app`). Wi-Fi passwords are not stored here.

To clear this data:
```bash
defaults delete com.weakup.app
```

### macOS Keychain

Wi-Fi passwords you choose to save are stored as generic-password items with the
service `com.weakup.app.wifi`, one per profile UUID. Removing a profile or using
**Remove Saved Password** deletes its item.

### Temporary Files and Other Files

When Weakup runs a helper command (`pmset`, `sudo`, `networksetup`, or
`osascript`), it writes that command's stdout and stderr to two short-lived files
in the user's temporary directory. They are removed as soon as the command
exits. The one-time authorization installer also validates a temporary copy of
the rule with `visudo` in `/etc/sudoers.d` before publishing it. Apart from those
temporary files, the app's preferences, Keychain items, recovery marker, and
root-owned sudoers rule described above, Weakup writes no files during normal
operation. The sudoers rule is written only after you approve the administrator
dialog.

Weakup does:
- Create no log files
- Use no analytics IDs
- Send no data to remote servers
- Keep activity history and settings on your Mac only

## Third-Party Services

Weakup uses no third-party services:
- No analytics (Google Analytics, Mixpanel, etc.)
- No crash reporting (Crashlytics, Sentry, etc.)
- No advertising
- No cloud services

## Open Source

Weakup is open source. You can:
- Review the source code
- Verify privacy claims
- Build from source yourself

Repository: [GitHub](https://github.com/Zzzode/weakup)

## Children's Privacy

Weakup does not collect any data from anyone, including children.

## Changes to This Policy

If we make changes to this privacy policy, we will update the "Last updated" date at the top of this document.

Since Weakup collects no data, significant privacy policy changes are unlikely.

## Your Rights

Since Weakup stores no personal data:
- There is no data to access
- There is no data to delete
- There is no data to export

The only stored preference (language) can be reset by:
1. Deleting the app
2. Running `defaults delete com.weakup.app`

## Contact

For privacy-related questions:
- Open an issue on GitHub
- Email: [your-email@example.com]

## Summary

| Question | Answer |
|----------|--------|
| Does Weakup collect personal data? | No |
| Does Weakup connect to the internet? | No |
| Does Weakup track usage? | No |
| Does Weakup share data with third parties? | No |
| What data is stored locally? | Preferences, activity history, and Wi-Fi profile metadata; optional Wi-Fi passwords in the macOS Keychain |
| Can I use Weakup offline? | Yes, no data leaves your Mac; Wi-Fi auto-connect only talks to the local Wi-Fi interface |

---

**Weakup respects your privacy by design.**
