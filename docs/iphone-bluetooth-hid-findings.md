# iPhone as a Bluetooth HID Mouse: Findings

Nov 2026 · research notes for the phone optical mouse project

## Summary

An iPhone app can act as a real Bluetooth mouse with nothing installed on the computer. iOS blocks the HID service when it's registered by its short 16-bit UUID, but accepts the identical service written in full 128-bit form. Several App Store apps already ship this, and there's an open-source iOS implementation to learn from.

For this project, that means no Mac companion app and no ESP32 bridge. The phone pairs directly with the computer as a standard Bluetooth Low Energy HID device (HID over GATT, or HOGP).

## Why it looked impossible

- Registering the HID service (`0x1812`) with `CBPeripheralManager` fails with `CBErrorDomain Code=8`, "The specified UUID is not allowed for this operation."
- An iOS app can't act as a Bluetooth Classic device, so the Classic HID profile (`0x1124`) isn't an option. Registering `0x1124` succeeds, but iOS treats it as an ordinary custom BLE service, and hosts ignore it.
- For years, the common conclusion on Apple's forums was that every "phone as mouse" app on the App Store used Wi-Fi and a desktop server.

## The workaround: expand the service UUID to 128 bits

The check is on how the UUID is written, not on which service it is. Expanding the 16-bit UUID onto the Bluetooth SIG base passes the check:

```
0x1812  ==  00001812-0000-1000-8000-00805F9B34FB
```

Per the Bluetooth Core spec, these are the same service. Results measured by feeding UUIDs one at a time to `addService:` (Mac_iPhone_touch, macOS 14.8.9):

| UUID passed to `addService:` | Result |
| --- | --- |
| `1812` (HID) | Rejected |
| `180A` (Device Information) | Rejected |
| `180F` (Battery) | Rejected |
| `00001812-0000-1000-8000-00805F9B34FB` | Accepted |
| `0000180A-0000-1000-8000-00805F9B34FB` | Accepted |

Only the service UUID needs expanding. A 16-bit characteristic such as `0x2A4D` (Report) inside a 128-bit service is accepted. darwin-bt-remote documents the same rule on iOS.

A minimal sketch of the registration (not a complete HOGP tree):

```swift
import CoreBluetooth

// CBUUID(string: "1812") is rejected with CBError.uuidNotAllowed
let hidService = CBMutableService(
  type: CBUUID(string: "00001812-0000-1000-8000-00805F9B34FB"),
  primary: true
)

// Input report: notify, and reads require encryption so the host bonds first
let inputReport = CBMutableCharacteristic(
  type: CBUUID(string: "2A4D"),
  properties: [.read, .notify],
  value: nil,
  permissions: [.readEncryptionRequired]
)
```

One side effect: `CBUUID` compares by bytes, so the 2-byte `1812` and the 16-byte form are not equal in your own code. Anything that matches on the service, such as scan filters or diagnostics, has to use the expanded form.

## What else a working HID peripheral needs

These come from the darwin-bt-remote and Mac_iPhone_touch notes. Each one fails silently if you get it wrong.

- **Build the whole GATT tree by hand.** iOS has no HID device role, so the HID service, Report Map, Report characteristics, HID Information, Control Point, and Protocol Mode all have to be constructed in `CBPeripheralManager`, in a layout hosts accept.
- **Require encryption on data characteristics.** With plain permissions, the host connects, every report subscribes, and every `updateValue` call succeeds, but no pointer appears and nothing errors. With encryption required, the host starts bonding on its own, and HID input works after that.
- **Except Protocol Mode (`0x2A4E`).** Hosts write it before pairing, so requiring encryption there makes pairing hang. It carries no input data, so leaving it plain is safe.
- **Don't set `.extendedProperties`** on Protocol Mode, Boot Keyboard Output, or Output Report characteristics. It silently adds a descriptor that changes the layout and breaks the host's HID binding.
- **Send a report as soon as a host subscribes.** Some hosts stall until they receive a first input report.
- **Keep the advertisement small.** Advertise only the HID service and a short name. A payload over 31 bytes, or a stale GATT cache on the host, can leave the device spinning in the pairing list.
- **Stale bonds need a full re-pair.** A stale bond on either side causes disconnects that only forgetting the device on both ends fixes.
- **Mouse reports for iOS hosts.** Absolute pointer reports don't carry button presses, so clicks need a relative report with zero motion. iOS also treats a held button with no new reports as idle, so held buttons need resending (Mac_iPhone_touch resends every 100 ms). This matters only if an iPhone or iPad is the host.

## Implementations that show it works

| Project | What it is | Hosts | Notes |
| --- | --- | --- | --- |
| [darwin-bt-remote](https://github.com/jqssun/darwin-bt-remote) | Open-source keyboard, mouse, and media remote for iPhone, iPad, and Mac | Windows XP SP2+, macOS, Linux, Android, ChromeOS, iPadOS 13+, tvOS, SteamOS | Needs iOS 15+ on the phone. On the App Store. AGPL-3.0 |
| [Mobile Mouse Bluetooth](https://bluetooth.mobilemouse.com/) | Commercial trackpad, keyboard, and air mouse | Mac (macOS 13+), iPad, Windows, Linux | Needs iOS 17.6+. Three-day trial, then subscription |
| [Spatial Pointer](https://apps.apple.com/us/app/spatial-pointer/id6759103550) | Gyro air mouse | Mac, iPad, Vision Pro, Meta Quest, PCs, TVs | Free. Pairs as a Bluetooth HID device |
| [Mac_iPhone_touch](https://github.com/Heresyouyou/Mac_iPhone_touch) | A Mac acting as a BLE HID mouse for an iPhone | iPhone 15 Pro, verified on real hardware | Same CoreBluetooth API, with very detailed notes on the pitfalls. MIT |

Earlier evidence: in early 2024, a developer on Apple's forums reported that the Bluetouch app had an iPad advertising the HID service, visible to Windows and Android hosts.

## Caveats and risks

- **Conflicting report.** One tool author (stass/blew) says the 128-bit form registers as a raw UUID that hosts won't recognize as the standard service. This contradicts the hands-on results above, so test every host you care about.
- **Undocumented behavior.** Apple deliberately reserves the short HID UUID. A future iOS release could close the 128-bit loophole.
- **Pairings can be hard to undo.** One Spatial Pointer reviewer says it left a Bluetooth link on their Vision Pro that couldn't be removed, even after deleting the app and resetting network settings.
- **Licensing.** darwin-bt-remote is AGPL. Studying it and forking it for personal use is fine. Putting its code in a closed-source or App Store app requires a commercial license from the author.
- **Background limits don't matter here.** iOS restricts Bluetooth advertising for apps in the background, but camera capture also needs the app in the foreground, so the mouse is foreground-only either way.

## Changes to the test plan

**Phase 0, add one check:** on your iOS version, register the expanded HID service UUID with `CBPeripheralManager`, start advertising, and confirm your Mac lists the phone as a pairable device.

**Phase 6, replaced:** the transport is now Bluetooth HID straight to the computer. The Swiss Knife fork and the ESP32 bridge become fallbacks.

- **6.1 Pairing matrix.** Pair with each host you'll use (your MacBook, a Windows PC, an iPad, Linux if you have it). Pass: the pointer moves and clicks register on every host.
- **6.2 Motion to photon.** Same method as before: a second phone films the phone and the screen at 240 fps, compared with a real mouse. Pass: added latency ≤ 30 ms median and ≤ 50 ms p95. The host sets the BLE connection interval, which adds directly to latency. `CBPeripheralManager.setDesiredConnectionLatency(_:for:)` can request a lower latency; measure whether it helps.
- **6.3 Reconnection.** Reconnect after the host sleeps, after the app relaunches, and after re-pairing from a stale bond. Pass: reconnects without re-pairing in the first two cases, and the documented re-pair procedure works in the third.
- **6.4 Coexistence.** Run the camera, torch, and tracker at full rate while streaming HID reports for 10 min. Pass: no dropped reports or disconnects, and the frame rate holds.

**Fallbacks, updated:** if the 128-bit workaround fails on a host you need, or Apple closes it, fall back to the Swiss Knife-style companion app over Wi-Fi or USB, or to an ESP32-S3 / nRF52 bridge that appears to the computer as a USB mouse.

## Suggested next step

Build darwin-bt-remote from source, pair it with your MacBook, and confirm the pointer moves. That checks the whole Bluetooth path on your phone in an evening, before writing any of your own HID code.

## Sources

- [Apple Developer Forums: Does iOS support to work as a HID device via bluetooth?](https://developer.apple.com/forums/thread/725238)
- [Apple Developer Forums: Why can I not establish an iOS device as a bluetooth HID device (UUID 1812)?](https://developer.apple.com/forums/thread/10324)
- [jqssun/darwin-bt-remote](https://github.com/jqssun/darwin-bt-remote)
- [Heresyouyou/Mac_iPhone_touch](https://github.com/Heresyouyou/Mac_iPhone_touch)
- [Mobile Mouse Bluetooth](https://bluetooth.mobilemouse.com/)
- [Spatial Pointer, App Store](https://apps.apple.com/us/app/spatial-pointer/id6759103550)
- [stass/blew](https://github.com/stass/blew)
