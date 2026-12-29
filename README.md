# HitchScope

Performance intelligence for iOS, broken down by whatever app state actually matters to you — not one blended average.

Every existing iOS monitoring tool reports app-wide averages — one hang-rate number, one launch-time percentile — which mathematically hides the exact condition you're trying to find. iOS 27's rebuilt MetricKit, with its StateReporting API, makes true state-level attribution possible for the first time without custom instrumentation. HitchScope is the SDK that gets that data out of your app and into [HitchScope](https://hitchscope.com) (or your own backend).

HitchScope is additive, not a replacement for your crash reporter. It plugs in alongside Crashlytics or Sentry and adds the state-level layer they don't have.

**HitchScope's SDK is deliberately not screen-specific.** Apple's StateReporting API is general — apps report transitions on any domain they choose, with MetricKit later breaking diagnostics down by whichever domains were active. HitchScope relays that data as-is; it doesn't privilege "screen" over any other use of the API. A few things people track with it:

```swift
import HitchScope

// Every domain you'll use has to be declared upfront - MetricKit fixes its
// enabled domains when the manager is constructed and can't add more later.
HitchScope.configure(apiKey: "YOUR_API_KEY", trackedStates: [
    "com.myapp.screen",
    "com.myapp.experiment.checkout_redesign",
    "com.myapp.subsystem",
])
```

**Current screen** — the obvious one, call it from `.onAppear` (SwiftUI) or `viewDidAppear` (UIKit):

```swift
HitchScope.reportState("com.myapp.screen", label: "Checkout")
```

**A/B experiment or feature-flag variant** — correlate performance with which arm a user is bucketed into:

```swift
HitchScope.reportState("com.myapp.experiment.checkout_redesign", label: "variant_b")
```

**A heavy subsystem being active** (camera/AR session, video playback, large list rendering) — these are disproportionate hang/memory sources regardless of which screen hosts them:

```swift
HitchScope.reportState("com.myapp.subsystem", label: "camera_active")
// ...
HitchScope.reportState("com.myapp.subsystem", label: nil) // clears the state when it ends
```

Other domains worth considering, not built in, just report them: funnel/flow stage (onboarding vs. main app vs. settings), user tier/entitlement, entry-point/attribution source for cold-start correlation.

## Metadata

`reportState` takes stable and volatile metadata (dates, strings, integers, floats) if a fixed label isn't enough context on its own. **A state's identity is its label *and* stable metadata together** — a transition happens when either one changes, not just the label:

```swift
HitchScope.reportState(
    "com.myapp.checkout", label: "paymentSheet",
    stableMetadata: ["userTier": .init("premium")]
)
```

For a value that changes *within* the same state — a running count, a progress percentage — use `updateVolatileMetadata` instead of calling `reportState` again:

```swift
HitchScope.updateVolatileMetadata("com.myapp.subsystem", ["frameRate": .init(currentFPS)])
```

This isn't just style: `reportState` is a no-op whenever the label and stable metadata both match the current state, so calling it again with only a new volatile value attached gets silently dropped — the label/stableMetadata matched, so nothing changed as far as StateReporting is concerned, and the volatile value you passed never lands. `updateVolatileMetadata` is the only way to update volatile-only data without starting a new transition.

Put continuously-changing values in volatile metadata, not in the label — Apple's own guidance is that a label like `"Score-\(score)"` fragments your data into buckets too small to be meaningful; a small, fixed set of labels (`"Low"`, `"Medium"`, `"High"`) is what state-reporting domains are for.

## Constraints worth knowing

- **Rate limit**: report state at human-interaction timescales (button taps, screen navigation) — calling `reportState`/`updateVolatileMetadata` in a tight loop or per-frame causes StateReporting to silently drop data. This is Apple's own limit, not something HitchScope can work around transparently.
- **Empty string vs. `nil`**: pass `nil` to clear a domain's active state. Passing `""` is refused by HitchScope (logged, not forwarded) — Apple's underlying API crashes the process on an empty string.
- **Undeclared domains are ignored** (logged): every domain you intend to use must be listed in `configure(trackedStates:)` up front.
- **The API key is checked at launch**: `configure` confirms the key with HitchScope in the background (at most once a day per key) and logs "API key accepted for <app>" or "API key rejected (401)" to the console, so a wrong key shows up right away instead of at the first report a day later. Offline, the check is skipped; it never affects reporting.

## Status

Real MetricKit/StateReporting wiring is in, both streams:

- **Diagnostics** (`MetricManager.diagnosticReports`) — crash, hang, launch, and memory-exception incidents, delivered immediately when they happen, relayed with the states active at the time.
- **Metrics** (`MetricManager.metricReports`) — aggregated, windowed data (hang-time histograms, scroll-hitch ratio, launch-time histograms, peak memory), delivered roughly once a day per Apple's own reporting cadence, broken down by state. This is where the interesting numbers are — a dogfooding session may show zero diagnostic events (nothing crashed) while still producing rich metrics data once a daily report lands, and that's expected, not a bug. Every `MetricResult` kind MetricKit provides gets relayed (not just the 4 with dedicated summary stats) — anything outside the built-in set is captured generically, so nothing is silently dropped even before HitchScope has custom handling for it.

Not yet handled: full symbolicated call stacks (payloads carry a small summary, not the full tree), sub-day metric windows (`MetricReport.intervalEntries` — deferred until their time-window anchoring is confirmed empirically).

## Delivery

Each diagnostic and each metric report is saved to disk before it's sent (one JSON file per batch in `Application Support/HitchScope/Outbox`, excluded from backup) and deleted once the server accepts it, so nothing is lost if the app quits before the upload goes through.

- **Retries:** a failed upload is retried once straight away, then again after about 30 seconds, 2 minutes and 10 minutes while the app is running. After that it waits for the next launch (`configure`) or the next time the app becomes active, and sends everything waiting then. No background tasks are used.
- **What retries:** everything except a 400 or 422, which mean the server can't accept the content, so that batch is dropped. Server errors (5xx), 408, 429, timeouts and network errors get the immediate retry; other statuses, such as a 403 or 404 from a proxy or a host that's down, wait for the later ones. A 401 (invalid API key) is never retried in the same launch, but the batch is kept for a later one.
- **Request size:** each request holds at most 500 items and about 900 KB, and is split again if the server answers 413. A single item that still gets a 413 is dropped.
- **State names:** a domain or label longer than 256 characters (the server's limit) is truncated and logged, in `configure` too, so declared domains still match.
- **Limits:** the outbox keeps at most 7 days or 2 MB of unsent data, dropping the oldest first.
- **No duplicates:** each diagnostic carries an `eventId`, and each item from a metric report carries the report's `reportId` with its `reportIndex` (0 to n-1). They're made once when the report arrives and saved with it in the outbox, so a retry resends the same IDs and the server stores each item once, even when the first try reached it but its response was lost. When part of a large batch was accepted before a later part failed, only the unsent part is kept and resent.

Each metric upload also carries `sdkVersion`, the `HitchScope.version` of the SDK that saved the batch (for example `"0.0.5"`), so the server can tell which SDK version sent its data. Batches saved by an older SDK, still waiting in the outbox after an update, are sent without it.

**Development builds:** metrics from a build run from Xcode (a simulator, or a device build whose provisioning profile allows debugging) carry `isDevelopmentBuild: true` in their `raw` data, so they don't count toward release comparisons. App Store, TestFlight, ad hoc and enterprise builds aren't flagged. Only reports recorded on the version that's running are flagged: a report from an earlier App Store version, delivered after you install a development build over it, still counts.

Each event and metric carries the app version, OS version and device model from its own MetricKit report (`appVersion`, `osVersion`, `deviceModel` on the event), so a report delivered after an app or OS update is still filed under the version it was recorded on. The same fields at the top of each upload are the device's values when the batch was saved, and only apply to an event that doesn't carry its own.

**Reports that span an update:** a MetricKit report covers a day. When the app was updated during that day, the report is filed under the newer version but also holds usage of the earlier one, and its metrics carry `includesMultipleApplicationVersions: true` in their `raw` data. The key is left out when the report covers one version. Like the IDs, it's saved with the metrics in the outbox, so a retry sends the same value.

## Requirements

Package floor is iOS 17+, so the app you add it to doesn't need to raise its own deployment target. All real functionality is built on APIs introduced in iOS 27, though — `HitchScope.configure`/`reportState`/`updateVolatileMetadata` are safe to call unconditionally on any supported OS version, but do nothing at all below iOS 27 (no MetricKit subscription is ever created). There's no partial/degraded functionality on 17-26 - it's a full no-op until the device is on 27.

## Installation

Swift Package Manager:

```swift
.package(url: "https://github.com/HitchScope/HitchScope.git", from: "0.0.1")
```

## Development

Requires Xcode with the iOS 27 SDK. `swift build`/`swift test` alone won't work — they compile for the macOS host by default, and this package is iOS-only (no macOS platform declared). Build and test against an iOS simulator instead:

```bash
xcodebuild test -scheme HitchScope -destination 'platform=iOS Simulator,name=iPhone 18 Pro'
```

(Swap in whatever simulator you have available — `xcrun simctl list devices` to see options.)

An `Example/` app is included for exercising local SDK changes on a simulator without publishing a release. See `Example/README.md`.

## Releasing

1. Set `HitchScope.version` in `Sources/HitchScope/HitchScope.swift` to the new version (`x.y.z`, no `v`), and merge that change.
2. Tag that commit with the same version (`git tag 0.0.5 && git push origin 0.0.5`).

The tag and the constant must match: the constant is what each metric upload reports as its `sdkVersion`.

## License

MIT — see [LICENSE](LICENSE).
