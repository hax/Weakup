# Closed-Lid Sleep & Wi-Fi Auto-Connect

This document explains the design and safety properties of the two features added
after 1.0.2, plus how to build with the pinned Swift toolchain.

![Wi-Fi auto-connect settings](../screenshots/wifi-auto-connect.png)

## Contents

- [Building with Swift 6.4.3](#building-with-swift-643)
- [Keep Awake With the Lid Closed](#keep-awake-with-the-lid-closed)
  - [What the setting does](#what-the-setting-does)
  - [The one-time administrator grant](#the-one-time-administrator-grant)
  - [Limitations and caveats](#limitations-and-caveats)
- [Wi-Fi Auto-Connect](#wi-fi-auto-connect)
  - [Scanning without Location permission](#scanning-without-location-permission)
  - [Joining](#joining)
  - [Password storage](#password-storage)
  - [Limitations](#limitations)
- [Tests](#tests)

## Building with Swift 6.4.3

The repository pins its local toolchain in `.swift-version`:

```bash
cat .swift-version   # 6.4.3
swift --version      # Apple Swift version 6.4.3 (...)
swift build
swift test
./build.sh
```

`swiftly` reads `.swift-version` and selects that toolchain for every `swift`
command. `build.sh` also invokes `swift` (not `xcrun swift`) so the pinned
toolchain is used. It warns but does not stop when the active Swift differs
from the pin, because CI and contributors may use a newer Xcode toolchain. If
you use a different toolchain, point the build at it:

```bash
SWIFT_CMD=/path/to/swift ./build.sh
```

CI is intentionally more permissive: GitHub-hosted runners use the Swift
version that ships with their current Xcode, so the workflows no longer require
an exact match to `.swift-version`. The package tools version is still 6.0.
Release builds use the latest stable Xcode available on the runner.

## Keep Awake With the Lid Closed

macOS treats closing a laptop lid as a strong request to sleep; ordinary power
assertions (`PreventUserIdleSystemSleep` and `PreventUserIdleDisplaySleep`) are
ignored. The reliable way to keep a Mac running with the lid closed is the
system-wide `pmset` flag:

```bash
sudo pmset -a disablesleep 1   # keep awake, even lid closed
sudo pmset -a disablesleep 0   # restore normal sleep
```

`disablesleep` is an undocumented `pmset` setting. It can appear as
`SleepDisabled` in `pmset -g`. Do not rely on a reboot to restore normal sleep.

### What the setting does

The checkbox **Keep Awake With Lid Closed** (settings → *Closed-Lid Sleep*)
enables a second layer on top of normal sleep prevention:

- It only applies while Weakup's normal sleep prevention is active.
- Starting sleep prevention raises `SleepDisabled` only when the setting is on
  and the administrator grant exists.
- Stopping sleep prevention (including timer expiry) lowers the flag **only if
  Weakup raised it**. A flag set by another tool or by the user is left alone.
- Quitting the app waits for the cleanup attempt through
  `applicationShouldTerminate` (`.terminateLater`) so restoring the flag is
  attempted before the process exits. Quitting still proceeds if that attempt
  fails; the crash marker stays and the next launch retries.
- Before raising the flag, Weakup writes a recovery marker to
  `~/Library/Application Support/Weakup/closed-lid-recovery`. The next launch
  checks the live flag and completes any pending restoration before applying
  the setting again. If the flag is already clear, it removes the marker.
- If restoration fails (for example the sudoers rule was removed externally),
  the marker stays and Settings shows the error and a **Restore Normal Sleep**
  action. That action can request permission for a one-time restore without
  installing a new rule.

### The one-time administrator grant

Asking for a password on every start/stop would be unusable for a menu-bar
utility, so the first activation starts one native macOS administrator dialog
(via `osascript ... with administrator privileges`). That dialog installs this
exact rule:

```sudoers
# Managed by Weakup. Permits only the two exact pmset commands below.
#501 ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1
```

(the rule uses the numeric user ID of the logged-in user). It is installed at
`/etc/sudoers.d/weakup-disablesleep-<uid>`, owned `root:wheel`, mode `0440`. The
manager:

1. builds the rule in memory using the numeric UID (no user-controlled text in
   the shell script),
2. base64-encodes the rule into a small script executed by the native
   authorization dialog,
3. validates the temporary fragment with `visudo` before publishing it, refuses
   to replace a conflicting file, and checks the full sudoers configuration,
4. checks both commands with `sudo -n -k -l -u root` as a preflight,
5. while the flag is already confirmed clear, checks that the restore command
   can actually run non-interactively before attempting to raise the flag.

Later toggles call `sudo -n -k -u root /usr/bin/pmset -a disablesleep 0|1` with a literal
argument array. No shell is involved on the app side, and sudoers matches
arguments literally: no other `pmset` arguments, no wildcard, and no
user-writable helper script are permitted by the rule. The worst case for
another process running as the same user is flipping the sleep flag; it is not
root code execution.

You can remove the grant from the settings UI (**Remove Authorization**, guarded
by a confirmation alert) or manually:

```bash
sudo rm "/etc/sudoers.d/weakup-disablesleep-$(id -u)"
```

In-app removal first turns the setting off and restores the sleep flag if
Weakup owns it. It refuses to delete the rule while restoration is pending, or
if the file does not match the rule Weakup installs. Restore normal sleep before
removing the rule manually.

### Limitations and caveats

- `disablesleep` is undocumented. Apple could change it; the UI reads the live
  value back with `pmset -g` after every change.
- The sleep flag is system-wide and has no ownership API. Avoid changing it
  with another tool or another login session while Weakup is managing it.
- Keeping a laptop awake with the lid closed in a bag can overheat it or drain
  the battery. Use it intentionally, ideally on power.
- This is incompatible with the Mac App Store (root escalation / writing outside
  the sandbox). It is a direct-download / source-build feature.
- The admin dialog is presented by macOS and may show `osascript` as the
  requesting process; the prompt text explains that Weakup is asking.

## Wi-Fi Auto-Connect

The **Auto-Connect Wi-Fi** setting manages a list of profiles. Each profile has:

| Field | Meaning |
|---|---|
| Label | User-facing name, e.g. Company Wi-Fi / Home Wi-Fi / Mobile Wi-Fi (editable) |
| SSID | Exact network name; one rule per SSID (case-sensitive, whitespace preserved) |
| Minimum Signal | Threshold in dBm (−90 … −30, default −70); a network qualifies at or above it |
| Mobile Hotspot | A switch: on means this is a mobile hotspot, off means a fixed network. Profiles saved before this switch existed are fixed. |
| When Detected | **Connect Automatically** or **Notify Me** |
| Enabled | Ignore this rule without deleting it |
| Password (optional) | Stored in the macOS Keychain; blank means "let macOS use a saved password" |

The **Add Network** menu offers **Add Current Wi-Fi**, the *Company Wi-Fi*,
*Home Wi-Fi*, and *Mobile Wi-Fi* labels, and **Custom…**. Every choice tries to
prefill the SSID from the current Wi-Fi, so choosing a preset label does not
require typing an SSID. **Add Current Wi-Fi** also starts the label with the
SSID; the label field has a **Presets** menu for the three template labels and
remains editable. All paths open the same editor for confirmation before
anything is saved.

You do not have to type the SSID. The authoritative current name comes from
`networksetup -getairportnetwork`. On macOS 15.6+ that command is redacted even
while connected, so Weakup can additionally check the link status with
`ipconfig getsummary` and offer the first entry from
`networksetup -listpreferredwirelessnetworks` as a **suggestion**. The sheet
labels it "Suggested current network", and the editor shows an orange hint
saying the name must be confirmed. A suggestion is never saved automatically
or used by monitoring to choose a network or verify a join. If it is wrong,
edit the prefilled SSID or cancel. This also works while auto-connect is off;
the Wi-Fi network sheet refreshes the name when it opens. If a confirmed
current network already has a rule, its editor is opened instead of creating
a duplicate.

The SSID editor shows the **current signal strength** for the name in the field
(for example "Current signal: -34 dBm"), refreshed after a short typing pause.
This gives a reference for choosing the minimum-signal threshold. If the network
is not in range or the scan fails, it says no signal was detected. This
directed preview scan does not change monitoring state.

![Wi-Fi profile editor with current signal and suggestion hint](../screenshots/wifi-profile-editor.png)

SSIDs are unique in the list. Adding a second rule for the same SSID, or
editing a rule to another rule's SSID, is rejected with a duplicate-SSID
message. The comparison is exact and case-sensitive (`HomeNet` and `homenet`
are different networks). To change a rule for a network you already have,
edit that rule rather than adding another one.
Duplicate rules left by an earlier build are collapsed to the first matching
rule when the profile list is loaded, and the cleaned list is saved back.

### Scanning without Location permission

macOS redacts SSIDs from general Wi-Fi scan results unless the app has Location
access. Weakup only performs **directed** CoreWLAN scans for the SSIDs the user
has already entered:

```swift
interface.scanForNetworks(withSSID: ssidData, includeHidden: true)
```

These calls return the matching network's RSSI without revealing other nearby
networks and without needing Location permission. The feature is intentionally
limited to configured SSIDs, which is also better for privacy.

- Auto-connect only runs while **sleep prevention is active**. Turning sleep
  prevention on starts the monitor (if the auto-connect switch is on) and
  performs an immediate scan; turning it off stops the timer and invalidates
  in-flight scans. The auto-connect switch stays on and the settings status says
  it is waiting for sleep prevention. While active the monitor scans every 20
  seconds; the timer is added to the main run loop in common modes.
- Scanning and joining run off the main actor. A second scan while one is in
  flight is a no-op.
- Editing a profile, disabling the feature, or turning sleep prevention off
  invalidates in-flight scan decisions.
- The current association is read with
  `networksetup -getairportnetwork <interface>` and link status is checked
  separately. If the SSID is hidden on an active link, or the association
  cannot be determined, automation pauses instead of assuming the Mac is
  disconnected or guessing the connected network from saved names.
- The current SSID can also be refreshed on demand from the settings sheet,
  even when monitoring is disabled. A result superseded by a newer read or a
  verified join is discarded rather than overwriting newer state, and the
  on-demand read retries so **Add Current Wi-Fi** never uses a stale cached
  name. If no fresh read can be committed after a few attempts, it reports the
  name as unreadable.

### Joining

Joining uses `/usr/sbin/networksetup -setairportnetwork <interface> <ssid> [password]`
with a literal argument array (no shell). Afterwards the manager polls the
current SSID for up to 15 seconds to verify the association. If it cannot
confirm the target, it reports the outcome without trying another network
in the same scan.

Before joining, candidates are filtered and ordered by:

1. enabled, valid profile,
2. belongs to the class being scanned (see below),
3. SSID is not the currently connected network,
4. strongest observed RSSI is at least the profile's threshold,
5. candidates are sorted by observed RSSI, ties keep list order.

#### Mobile hotspots and fixed networks

Every profile has a **Mobile Hotspot** switch. A profile with the switch off is
a fixed network, and profiles saved before the switch existed are fixed.
Switching only ever happens between the two kinds, because the scan looks only
at the other kind:

| Current connection | Profiles scanned |
|---|---|
| A fixed network (including a connected network with no profile) | mobile hotspots only |
| A mobile hotspot | fixed networks only |
| Disconnected | both kinds |

There is no comparison between the current network's signal and a candidate's:
the candidate only has to be active (RSSI at least its threshold). If several
candidates of the target kind are active, the strongest is tried first. The scan
tries the next candidate only if the join command explicitly fails; failed
attempts have a 60-second cooldown per profile. `Notify Me` profiles notify
when detected in the scanned class but never cause a switch and never block
an automatic connection.
A notify-only profile notifies once until its network disappears or drops below
the threshold, then can notify again.

#### Suppressing the network just left

After any verified switch — automatic, a **Connect** action, or the user
choosing another network in System Settings — the network that was left is
**suppressed**. While the Mac is connected to another network, the suppressed
network is not a join target. It becomes eligible again only after scans have
not detected it at all for a continuous 10 minutes (configurable through
`WiFiAutoConnectConfiguration.suppressionDuration`). Seeing it again — even
weakly, below its threshold — resets the absence timer. Suppression is in-memory
application state and is not persisted across app launches; it is also dropped
when the Mac disconnects (a suppressed network may then be joined again) and
when monitoring stops.

Only the network just left is tracked; a new switch replaces the suppressed
network.

Notification delivery requires system notification permission and the global
notifications toggle. If notifications are unavailable (or disabled) the
settings status says so and the candidate is retried later. Only the **Connect**
action requests a join, and the rule must still be enabled and point to the
same SSID shown in the notification.

### Password storage

Passwords are stored as generic-password Keychain items with the service
`com.weakup.app.wifi` and an account name of `profile.<profile UUID>`. They are
never put in UserDefaults, logs, or the profile JSON. Removing a profile deletes
its Keychain item. Leaving the password field empty for an existing profile
keeps it; use **Remove Saved Password** to delete it explicitly.

`networksetup` receives a provided password as a single process argument for
the lifetime of that short-lived join. Leaving the field empty avoids that
entirely and lets macOS use credentials it already saved. There is no shell
involved in either path.

### Limitations

- The app must be running for monitoring to happen (it is a menu-bar app).
- Networks needing a captive-portal login, enterprise 802.1X profiles or other
  extra authentication need the system's own flow; Weakup will only attempt the
  standard join and report a failure.
- Wi-Fi may be unavailable, powered off, or the scan can be rate-limited; these
  produce a visible failure status and are retried on the next interval.
- Profiles only match SSIDs you explicitly configured; nearby networks are
  never enumerated.
- macOS 15.6+ redacts the current SSID even while connected. The first-preferred
  network suggestion was checked on macOS 15.7.9 against an active connection:
  it selected the only preferred network that a directed scan found in range,
  and its channel matched `CWInterface.wlanChannel()`. The OS did not
  independently confirm the name (that needs Location permission), so it is
  offered only as a confirmation-required suggestion. It is not used as an
  authoritative SSID. Without an authoritative read on an active link, Weakup
  cannot decide whether to switch or verify the result of a join.
- A real association was not verified in the development environment used for
  this change (there were no test-network credentials). The scan, Keychain
  storage, and all join/cooldown decisions are covered by tests; the actual
  `networksetup` join and SSID read-back still need a hardware check.

## Tests

Unit tests cover profile validation, rule ranking, auto-connect and notify-only
flows, cooldowns, timeouts, password update semantics, persistence, SSID
parsing and suggestion handling, editor signal reads, and stale-read
suppression:

```bash
swift test --filter WiFiAutoConnectManagerTests
swift test --filter ClosedLidSleepManagerTests
```

The closed-lid tests use a fake command executor; they validate the sudoers rule
with `/usr/sbin/visudo -c -f` but never grant real privileges or change the real
`SleepDisabled` flag.
