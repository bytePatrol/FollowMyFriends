<div align="center">

<img src="FollowMyFriends/App/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="112" alt="FollowMyFriends icon">

# FollowMyFriends

**Your Find My friends as device trackers in Home Assistant.**

[![Latest release](https://img.shields.io/github/v/release/bytePatrol/FollowMyFriends?label=release)](https://github.com/bytePatrol/FollowMyFriends/releases/latest)
![macOS 14 or later](https://img.shields.io/badge/macOS-14%2B-black?logo=apple)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)
[![MIT license](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

[Download](https://github.com/bytePatrol/FollowMyFriends/releases/latest) · [Setup](#setup) · [Home Assistant](#home-assistant) · [Privacy](#privacy-and-consent) · [Troubleshooting](#troubleshooting)

<img src="docs/images/tracker.png" width="860" alt="Tracker screen: three example people with freshness badges, and a detail panel with a map and MQTT topic">

<sub>All names, contact details and locations in these screenshots are invented.</sub>

</div>

FollowMyFriends is a native macOS app. It reads the locations that people already share with you from the local Find My database on your Mac, and publishes the ones you choose to Home Assistant through your own MQTT broker. It has no account or cloud service of its own.

> **Unofficial.** This project is not affiliated with, endorsed by or supported by Apple. It relies on an undocumented local database format, so a macOS update can break it until the app is updated.

## How it works

```mermaid
flowchart LR
    A[Find My on your Mac] -->|writes| B[(Encrypted local database)]
    B -->|read and decrypted in memory| C[FollowMyFriends]
    C -->|only the people you choose| D[Your MQTT broker]
    D -->|discovery| E[Home Assistant]
    C -.->|optional hidden refresh| A
```

## Features

- **Three refresh strategies**

  | Strategy | What a scheduled poll does | Opens Find My? |
  |---|---|---|
  | Passive (default) | Reads what macOS has already written | Never |
  | Scheduled launch | Opens Find My hidden, waits, reads, then quits the copy it opened | Every poll |
  | Launch when stale | The same, but only when no tracked person has a recent fix | When needed |

- **Adaptive refresh.** Optional. Polls faster while someone is moving and slower when everyone is stationary. Fast sessions are capped and followed by a cooldown.
- **Launch safeguards.** At least 45 seconds between Find My launches, and an hourly limit. The app quits only a Find My instance it can prove it opened, and leaves alone any instance you bring to the front.
- **Correct database reads.** Write-ahead log frames are validated (salts, checksums, commit boundaries) before use, and decryption happens in memory.
- **Home Assistant discovery.** Device trackers appear automatically. Home Assistant works out zones from GPS, and trackers become unavailable when data is too old or the app disconnects.
- **Reliable MQTT.** Reconnects automatically with backoff and publishes a Last Will.
- **Menu bar controls** (from v2.1). See the status, start or stop tracking, or refresh with the window closed. Turn off **Show in Dock** to run from the menu bar only.
- **Also:** night mode, arrival and departure notifications, launch at login, resume after relaunch, and a searchable log.

## Screenshots

| Choose who to track | Control how often it refreshes |
|:---:|:---:|
| <img src="docs/images/people.png" width="420" alt="People screen: available contacts and tracked people with color and on/off controls"> | <img src="docs/images/settings.png" width="420" alt="Settings screen: MQTT connection and refresh strategy"> |
| **See what it is doing** | **Control it from the menu bar** |
| <img src="docs/images/logs.png" width="420" alt="Logs screen: polls, location fixes and MQTT publishes"> | <img src="docs/images/menu-bar.png" width="171" alt="Menu bar menu: tracking and MQTT status, Stop Tracking, Refresh Now, Open and Quit"> |

## Requirements

- macOS 14 Sonoma or later, on Apple silicon or Intel. Current development and testing is on macOS 27; other versions have had less testing.
- A Mac signed in to Find My, with at least one person sharing their location with you.
- The 32-byte key for your own Find My database (see [Setup](#setup)).
- An MQTT 3.1.1 broker, and Home Assistant with the [MQTT integration](https://www.home-assistant.io/integrations/mqtt/).

## Install

1. Download the DMG and its `.sha256` file from the [latest release](https://github.com/bytePatrol/FollowMyFriends/releases/latest).
2. Optionally, check the download from the folder that contains both files: `shasum -a 256 -c FollowMyFriends-v*.dmg.sha256`
3. Open the DMG and drag **FollowMyFriendsOpt** to **Applications**.

## Setup

1. **Get the key.** Follow [findmy-key-extractor](https://github.com/manonstreet/findmy-key-extractor) on your own Mac. Read that project's instructions and security implications first. Then store the key privately:

   ```sh
   mkdir -p ~/Library/Application\ Support/FollowMyFriendsOpt
   chmod 700 ~/Library/Application\ Support/FollowMyFriendsOpt
   mv LocalStorage.key ~/Library/Application\ Support/FollowMyFriendsOpt/
   chmod 600 ~/Library/Application\ Support/FollowMyFriendsOpt/LocalStorage.key
   ```

   Anyone with this key and access to your account's files can read your Find My data. Never share or commit it.
2. **Grant Full Disk Access.** Add FollowMyFriendsOpt in **System Settings → Privacy & Security → Full Disk Access**, then reopen the app. The in-app folder picker is an alternative, but its access may not survive a relaunch.
3. **Choose the key.** In **Settings → Key File**, click **Auto-Detect** or **Browse…**.
4. **Connect MQTT.** Enter the host, port, username and password, then click **Test Connection**. An empty host turns MQTT off. The password is stored in your Keychain.
5. **Choose people.** Add them under **People**, then click **Start Tracking**.

## Refresh rate

For roughly one-minute polling, choose **Scheduled launch** and click **Use E3 settings (≈60 s cycle)**. "E3" is the name of the experiment that tested this setup.

**A one-minute cycle is not a one-minute GPS fix.** The app can ask for an update, but Apple's service and the other person's device decide whether a new fix arrives. Some people update about once a minute and others much less often. Network coverage, battery state, sleep and sharing settings all matter.

Each Find My launch requests fresh locations from **everyone** who shares with you, not only the people you track here. Use Passive, adaptive refresh or longer intervals unless you need the faster rate.

The Mac must be awake. **Keep Mac awake while tracking** prevents idle sleep.

## Home Assistant

Trackers appear under **Settings → Devices & services → MQTT** after the first publish.

| Topic | Content |
|---|---|
| `homeassistant/device_tracker/{slug}/config` | Discovery (retained) |
| `{prefix}{slug}/attributes` | Location (retained) |
| `{prefix}{slug}/availability` | Per-person availability (retained) |
| `{prefix}fmf_bridge/availability` | App availability and Last Will (retained) |
| `{prefix}fmf_bridge/heartbeat` | Heartbeat |

The default prefix is `homeassistant/device_tracker/`. Example attributes, with synthetic values:

```json
{
  "gps_accuracy": 10,
  "latitude": 10.0,
  "location_label": "Example",
  "location_timestamp": "2026-01-01T12:00:00Z",
  "longitude": 20.0,
  "motion_state": "stationary",
  "stale": false
}
```

Use a tracker like any other. For example, to be notified when someone gets home (replace the entity ID with yours):

```yaml
automation:
  - alias: "Alex is home"
    triggers:
      - trigger: zone
        entity_id: device_tracker.alex_example
        zone: zone.home
        event: enter
    actions:
      - action: notify.notify
        data:
          message: "Alex just got home."
```

`location_timestamp` is when the device recorded the fix. `stale` becomes true after 15 minutes, and the tracker becomes unavailable after 6 hours.

## Privacy and consent

- **Get consent.** Someone sharing their location in Find My has not necessarily agreed to have it recorded in Home Assistant or requested every minute. Tell the people you track, and stop if they ask. Local law may also apply.
- Location data goes to the MQTT broker you configure. The detail panel also shows a map, which uses Apple's map service.
- MQTT is **not encrypted by this app** (no TLS). Use a trusted network or a VPN.
- Retained MQTT messages and Home Assistant's recorder keep locations outside this app. Manage their retention and access there.
- Settings and logs are readable only by your user account. Settings contain the identifiers of the people you track.

## Troubleshooting

| Symptom | What to check |
|---|---|
| "Database access required" | Grant Full Disk Access to **FollowMyFriendsOpt**, then reopen the app. |
| "Key verification failed" | The key must be the 32-byte key for this Mac's own Find My database. |
| MQTT stays disconnected | Check the host, port and login, then use **Test Connection**. The connection is not encrypted, so a broker that accepts only TLS will not work. |
| Locations are old | Passive only reads what macOS has already written. Try **Scheduled launch**, and check that the Mac is awake and that Find My itself shows a newer location. |
| Refreshes are blocked | Quit Find My. The app never closes a copy that you opened. |
| Tracker is unavailable in Home Assistant | There has been no new fix for 6 hours, or tracking is stopped. Long night-mode hours can cause this too. |
| Menu bar icon is missing | macOS may be hiding it. Open the app again from Applications to get its window back. |

**Logs** shows each poll and publish. When reporting a problem, use **Settings → Copy diagnostics**, which contains counts and states only. Logs contain the display names you chose, so remove those before sharing them.

## Known limitations

- Depends on undocumented Find My behavior and may stop working after a macOS update.
- Cannot guarantee how fresh or accurate a location is.
- Tracks people only, not AirTags or other items.
- Scheduled refreshes pause while you have Find My open. The app shows a warning after 15 minutes; quit Find My to resume. This can also happen if FollowMyFriends crashes or is force-quit during a refresh.
- If the Keychain asks for access to the MQTT password, tracking waits until you answer.
- Full Disk Access and Keychain approval are tied to the app's signature, so switching between a release and your own build means granting them again.

## Upgrading from v1.0

v2 is a separate app: **FollowMyFriendsOpt**, bundle ID `com.followmyfriends.opt` (v1 was `com.followmyfriends.app`).

1. Quit v1 and turn off its launch-at-login setting. Never run both: they publish to the same trackers.
2. Install v2 and grant it Full Disk Access.
3. On first launch v2 copies v1's settings without changing them, and starts in Passive with adaptive refresh and launch at login off. Review every setting. macOS may ask before v2 can use the saved MQTT password.
4. Existing Home Assistant entities keep their identity as long as display names stay the same. Check automations, because state now comes from GPS zones and trackers can become unavailable.

## Build from source

Requires Xcode 16 or later. [XcodeGen](https://github.com/yonaskolb/XcodeGen) is needed only if you change `project.yml`.

```sh
git clone https://github.com/bytePatrol/FollowMyFriends.git
cd FollowMyFriends
open FollowMyFriendsOpt.xcodeproj     # scheme: FollowMyFriends
```

Run the tests from the command line. They use synthetic data and never open Find My:

```sh
xcodebuild -resolvePackageDependencies -project FollowMyFriendsOpt.xcodeproj -clonedSourcePackagesDirPath build/SourcePackages
Tools/test.sh
```

`Tools/release.sh` builds the signed and notarized DMG; it needs your own Developer ID certificate. `DRY_RUN=1 Tools/release.sh` exercises the packaging without one.

## License

MIT. See [LICENSE](LICENSE). Uses [CocoaMQTT](https://github.com/emqx/CocoaMQTT). Thanks to manonstreet for [findmy-key-extractor](https://github.com/manonstreet/findmy-key-extractor).
