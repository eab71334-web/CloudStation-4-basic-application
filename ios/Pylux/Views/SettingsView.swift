// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Settings matching Android's SettingsActivity exactly

import Foundation
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import os.log

private let settingsLog = OSLog(subsystem: "com.cloudstation4.stream", category: "Settings")

/// When `true`, shows Motion, Verbose Logging, and Session Logs in General. Keep `false` until wired:
/// - Motion: `StreamInput` device gyro → session (see `StreamInput.swift`).
/// - Verbose logging: read `StreamPreferences.logVerbose` in logging / Chiaki bridge.
/// - Session logs: UI to export prior session logs.
private let showWorkInProgressGeneralSettings = false

extension Notification.Name {
    /// Posted after `StreamPreferences.save()` so an active `StreamSession` can refresh cached toggles without keychain reads per rumble event.
    static let streamPreferencesDidChange = Notification.Name("com.cloudstation4.streamPreferencesDidChange")
    /// Posted when `CloudDatacenterStore` saves ping rows so Settings pickers reload RTT labels.
    static let cloudDatacentersDidUpdate = Notification.Name("com.pylux.cloudDatacentersDidUpdate")
}

// MARK: - Stream Preferences (matches Android's Preferences)

struct StreamResolution: Equatable {
    let width: Int
    let height: Int
    var label: String { "\(height)p" }
}

/// All remote play resolution options (matches Android: 360p, 540p, 720p, 1080p)
let kResolutions: [StreamResolution] = [
    StreamResolution(width: 640, height: 360),
    StreamResolution(width: 960, height: 540),
    StreamResolution(width: 1280, height: 720),
    StreamResolution(width: 1920, height: 1080),
]

/// Cloud Library (PSCloud) resolution options (matches Android: 720p-4K)
let kCloudResolutionsPscloud: [(label: String, value: String, width: Int, height: Int)] = [
    ("720p (1280x720)", "720", 1280, 720),
    ("1080p (1920x1080)", "1080", 1920, 1080),
    ("1440p (2560x1440)", "1440", 2560, 1440),
    ("2160p (3840x2160) - 4K", "2160", 3840, 2160),
]

/// Cloud Catalog (PSNow) resolution options (matches Android: 720p/1080p)
let kCloudResolutionsPsnow: [(label: String, value: String, width: Int, height: Int)] = [
    ("720p (1280x720)", "720", 1280, 720),
    ("1080p (1920x1080)", "1080", 1920, 1080),
]

/// Where the motion data (gyro/accel/orientation) streamed to the console comes from.
enum MotionSource: String, Codable, CaseIterable, Identifiable {
    case auto        // controller when it has sensors, else this device
    case controller  // controller only
    case phone       // this device only
    case off         // no motion
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return csT("Auto (controller, fall back to phone)")
        case .controller: return csT("Controller only")
        case .phone: return csT("Phone only")
        case .off: return csT("Off")
        }
    }
}

struct StreamPreferences: Codable {
    // Remote Play
    var resolutionIndex: Int = 2       // default 720p (index 2 in updated array, matches Android)
    var fps: Int = 60
    var bitrate: Int = 0               // 0 = auto (matches Android null -> auto)
    var codec: Int = 1                 // 0=H264, 1=H265 (matches Android default H265)
    /// CloudStation: low quality = 540p, 30 fps, 2.5 Mbps (for slow connections / relay stutter).
    var lowQuality: Bool = false

    // General
    var swapCrossMoon: Bool = false
    var rumbleEnabled: Bool = true      // matches Android default true
    /// Rumble strength percent, 0–500 (100 = 1x). Matches Android's rumbleIntensity.
    var rumbleIntensity: Int = 100
    var motionSource: MotionSource = .auto
    var touchHapticsEnabled: Bool = true // matches Android default true
    var adaptiveTriggersEnabled: Bool = true // DualSense adaptive triggers (physical DualSense only)
    var logVerbose: Bool = false

    /// Stream overlay: full on-screen controls (matches Android `onScreenControlsEnabled`, default true)
    var onScreenControlsEnabled: Bool = true
    /// Stream overlay: touchpad-only strip (matches Android `touchpadOnlyEnabled`, default false)
    var touchpadOnlyEnabled: Bool = false
    /// In-stream performance stats overlay toggle (matches Android `streamStatsOverlayEnabled`, default false)
    var streamStatsOverlayEnabled: Bool = false

    // Cloud Game Library (PSCloud)
    var cloudResolutionPscloud: String = "720"      // matches Android default
    var cloudDatacenterPscloud: String = "Auto"     // matches Android default
    var cloudBitratePscloud: Int = 20000            // kbps, matches Qt/Android default 20 Mbps

    // Cloud Game Catalog (PSNow)
    var cloudResolutionPsnow: String = "720"        // matches Android default
    var cloudDatacenterPsnow: String = "Auto"       // matches Android default
    var cloudBitratePsnow: Int = 20000              // kbps, matches Qt/Android default 20 Mbps

    /// Cloud streaming game language (BCP-47, e.g. "de-DE"). Empty = follow the
    /// detected catalog locale.
    var cloudGameLanguage: String = ""

    static let cloudBitrateMinKbps = 2000
    static let cloudBitrateMaxKbps = 200_000
    static let cloudBitrateDefaultKbps = 20000

    private enum CodingKeys: String, CodingKey {
        case resolutionIndex, fps, bitrate, codec, lowQuality
        case swapCrossMoon, rumbleEnabled, rumbleIntensity, motionSource, touchHapticsEnabled, logVerbose
        case motionEnabled // legacy bool, migrated into motionSource
        case adaptiveTriggersEnabled
        case onScreenControlsEnabled, touchpadOnlyEnabled
        case cloudResolutionPscloud, cloudDatacenterPscloud, cloudBitratePscloud
        case cloudResolutionPsnow, cloudDatacenterPsnow, cloudBitratePsnow
        case cloudGameLanguage
        case cloudLanguage // legacy key
    }

    init(
        resolutionIndex: Int = 2,
        fps: Int = 60,
        bitrate: Int = 0,
        codec: Int = 1,
        swapCrossMoon: Bool = false,
        rumbleEnabled: Bool = true,
        rumbleIntensity: Int = 100,
        motionSource: MotionSource = .auto,
        touchHapticsEnabled: Bool = true,
        logVerbose: Bool = false,
        onScreenControlsEnabled: Bool = true,
        touchpadOnlyEnabled: Bool = false,
        cloudResolutionPscloud: String = "720",
        cloudDatacenterPscloud: String = "Auto",
        cloudBitratePscloud: Int = StreamPreferences.cloudBitrateDefaultKbps,
        cloudResolutionPsnow: String = "720",
        cloudDatacenterPsnow: String = "Auto",
        cloudBitratePsnow: Int = StreamPreferences.cloudBitrateDefaultKbps,
        cloudGameLanguage: String = ""
    ) {
        self.resolutionIndex = resolutionIndex
        self.fps = fps
        self.bitrate = bitrate
        self.codec = codec
        self.swapCrossMoon = swapCrossMoon
        self.rumbleEnabled = rumbleEnabled
        self.rumbleIntensity = Self.clampRumbleIntensity(rumbleIntensity)
        self.motionSource = motionSource
        self.touchHapticsEnabled = touchHapticsEnabled
        self.logVerbose = logVerbose
        self.onScreenControlsEnabled = onScreenControlsEnabled
        self.touchpadOnlyEnabled = touchpadOnlyEnabled
        self.cloudResolutionPscloud = cloudResolutionPscloud
        self.cloudDatacenterPscloud = cloudDatacenterPscloud
        self.cloudBitratePscloud = Self.clampCloudBitrateKbps(cloudBitratePscloud)
        self.cloudResolutionPsnow = cloudResolutionPsnow
        self.cloudDatacenterPsnow = cloudDatacenterPsnow
        self.cloudBitratePsnow = Self.clampCloudBitrateKbps(cloudBitratePsnow)
        self.cloudGameLanguage = cloudGameLanguage
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        resolutionIndex = try c.decodeIfPresent(Int.self, forKey: .resolutionIndex) ?? 2
        fps = try c.decodeIfPresent(Int.self, forKey: .fps) ?? 60
        bitrate = try c.decodeIfPresent(Int.self, forKey: .bitrate) ?? 0
        codec = try c.decodeIfPresent(Int.self, forKey: .codec) ?? 1
        lowQuality = try c.decodeIfPresent(Bool.self, forKey: .lowQuality) ?? false
        swapCrossMoon = try c.decodeIfPresent(Bool.self, forKey: .swapCrossMoon) ?? false
        rumbleEnabled = try c.decodeIfPresent(Bool.self, forKey: .rumbleEnabled) ?? true
        rumbleIntensity = Self.clampRumbleIntensity(
            try c.decodeIfPresent(Int.self, forKey: .rumbleIntensity) ?? 100
        )
        if let source = try c.decodeIfPresent(MotionSource.self, forKey: .motionSource) {
            motionSource = source
        } else {
            // Migrate the legacy motionEnabled bool (Off keeps motion off; anything else = Auto).
            let legacy = try c.decodeIfPresent(Bool.self, forKey: .motionEnabled) ?? true
            motionSource = legacy ? .auto : .off
        }
        touchHapticsEnabled = try c.decodeIfPresent(Bool.self, forKey: .touchHapticsEnabled) ?? true
        adaptiveTriggersEnabled = try c.decodeIfPresent(Bool.self, forKey: .adaptiveTriggersEnabled) ?? true
        logVerbose = try c.decodeIfPresent(Bool.self, forKey: .logVerbose) ?? false
        onScreenControlsEnabled = try c.decodeIfPresent(Bool.self, forKey: .onScreenControlsEnabled) ?? true
        touchpadOnlyEnabled = try c.decodeIfPresent(Bool.self, forKey: .touchpadOnlyEnabled) ?? false
        cloudResolutionPscloud = try c.decodeIfPresent(String.self, forKey: .cloudResolutionPscloud) ?? "720"
        cloudDatacenterPscloud = try c.decodeIfPresent(String.self, forKey: .cloudDatacenterPscloud) ?? "Auto"
        cloudBitratePscloud = Self.clampCloudBitrateKbps(
            try c.decodeIfPresent(Int.self, forKey: .cloudBitratePscloud) ?? Self.cloudBitrateDefaultKbps
        )
        cloudResolutionPsnow = try c.decodeIfPresent(String.self, forKey: .cloudResolutionPsnow) ?? "720"
        cloudDatacenterPsnow = try c.decodeIfPresent(String.self, forKey: .cloudDatacenterPsnow) ?? "Auto"
        cloudBitratePsnow = Self.clampCloudBitrateKbps(
            try c.decodeIfPresent(Int.self, forKey: .cloudBitratePsnow) ?? Self.cloudBitrateDefaultKbps
        )
        cloudGameLanguage = try c.decodeIfPresent(String.self, forKey: .cloudGameLanguage)
            ?? c.decodeIfPresent(String.self, forKey: .cloudLanguage) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(resolutionIndex, forKey: .resolutionIndex)
        try c.encode(fps, forKey: .fps)
        try c.encode(bitrate, forKey: .bitrate)
        try c.encode(codec, forKey: .codec)
        try c.encode(lowQuality, forKey: .lowQuality)
        try c.encode(swapCrossMoon, forKey: .swapCrossMoon)
        try c.encode(rumbleEnabled, forKey: .rumbleEnabled)
        try c.encode(rumbleIntensity, forKey: .rumbleIntensity)
        try c.encode(motionSource, forKey: .motionSource)
        try c.encode(touchHapticsEnabled, forKey: .touchHapticsEnabled)
        try c.encode(adaptiveTriggersEnabled, forKey: .adaptiveTriggersEnabled)
        try c.encode(logVerbose, forKey: .logVerbose)
        try c.encode(onScreenControlsEnabled, forKey: .onScreenControlsEnabled)
        try c.encode(touchpadOnlyEnabled, forKey: .touchpadOnlyEnabled)
        try c.encode(cloudResolutionPscloud, forKey: .cloudResolutionPscloud)
        try c.encode(cloudDatacenterPscloud, forKey: .cloudDatacenterPscloud)
        try c.encode(cloudBitratePscloud, forKey: .cloudBitratePscloud)
        try c.encode(cloudResolutionPsnow, forKey: .cloudResolutionPsnow)
        try c.encode(cloudDatacenterPsnow, forKey: .cloudDatacenterPsnow)
        try c.encode(cloudBitratePsnow, forKey: .cloudBitratePsnow)
        try c.encode(cloudGameLanguage, forKey: .cloudGameLanguage)
    }

    static func clampRumbleIntensity(_ percent: Int) -> Int {
        min(500, max(0, percent))
    }

    static func clampCloudBitrateKbps(_ kbps: Int) -> Int {
        min(cloudBitrateMaxKbps, max(cloudBitrateMinKbps, kbps))
    }

    func cloudBitrateKbps(for serviceType: String) -> Int {
        let raw = serviceType == "pscloud" ? cloudBitratePscloud : cloudBitratePsnow
        return Self.clampCloudBitrateKbps(raw)
    }

    var resolution: StreamResolution {
        if lowQuality { return kResolutions[1] }   // 540p
        let i = max(0, min(resolutionIndex, kResolutions.count - 1))
        return kResolutions[i]
    }

    /// Auto bitrate based on resolution/codec (matches Android videoProfileDefaultBitrate)
    var autoBitrate: Int {
        switch resolution.height {
        case 360:  return codec == 1 ? 4000 : 5000
        case 540:  return codec == 1 ? 6000 : 8000
        case 720:  return codec == 1 ? 8000 : 10000
        case 1080: return codec == 1 ? 12000 : 15000
        default:   return 10000
        }
    }

    /// Effective bitrate (user value or auto)
    /// Low quality caps the frame rate at 30.
    var effectiveFps: Int { lowQuality ? min(fps, 30) : fps }

    var effectiveBitrate: Int {
        if lowQuality { return (bitrate >= 1000 && bitrate <= 50000) ? min(bitrate, 2500) : 2500 }
        return (bitrate >= 2000 && bitrate <= 50000) ? bitrate : autoBitrate
    }

    /// Cloud resolution dimensions for PSCloud
    var cloudResolutionDimensionsPscloud: (width: Int, height: Int) {
        if let r = kCloudResolutionsPscloud.first(where: { $0.value == cloudResolutionPscloud }) {
            return (r.width, r.height)
        }
        return (1280, 720)
    }

    /// Cloud resolution dimensions for PSNow
    var cloudResolutionDimensionsPsnow: (width: Int, height: Int) {
        if let r = kCloudResolutionsPsnow.first(where: { $0.value == cloudResolutionPsnow }) {
            return (r.width, r.height)
        }
        return (1280, 720)
    }

    static func load() -> StreamPreferences {
        if let data = SecureStore.shared.streamPreferencesData,
           let prefs = try? JSONDecoder().decode(StreamPreferences.self, from: data) {
            return prefs
        }
        return StreamPreferences()
    }

    func save() {
        SecureStore.shared.streamPreferencesData = try? JSONEncoder().encode(self)
        NotificationCenter.default.post(name: .streamPreferencesDidChange, object: nil)
    }
}

// MARK: - Datacenter list storage (matches Android cloud_datacenters_json_*)

enum CloudDatacenterStore {
    /// Whether a non-empty datacenter list is already persisted. Used to avoid
    /// clobbering previously-measured ping RTTs with a no-RTT/dummy list.
    static func hasStoredDatacenters(for serviceType: String) -> Bool {
        let data = serviceType == "pscloud"
            ? SecureStore.shared.pscloudDatacentersData
            : SecureStore.shared.psnowDatacentersData
        guard let data,
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return false }
        return !arr.isEmpty
    }

    /// Save datacenter list after allocation (called from the cloud streaming backend)
    static func saveDatacenters(_ datacenters: [[String: Any]], for serviceType: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: datacenters) else { return }
        if serviceType == "pscloud" {
            SecureStore.shared.pscloudDatacentersData = data
        } else {
            SecureStore.shared.psnowDatacentersData = data
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .cloudDatacentersDidUpdate, object: nil)
        }
    }

    /// `JSONSerialization` decodes JSON numbers as `Double`/`NSNumber`; `value as? Int` is usually nil.
    private static func jsonInt(_ value: Any?) -> Int? {
        switch value {
        case let i as Int: return i
        case let n as NSNumber: return n.intValue
        case let d as Double: return Int(d)
        default: return nil
        }
    }

    /// Load datacenter list for settings dropdown
    static func loadDatacenters(for serviceType: String) -> [(name: String, ping: Int)] {
        let data = serviceType == "pscloud"
            ? SecureStore.shared.pscloudDatacentersData
            : SecureStore.shared.psnowDatacentersData
        guard let data,
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return arr.compactMap { dc in
            guard let name = dc["dataCenter"] as? String else { return nil }
            let ping = jsonInt(dc["rtt"]) ?? 0
            return (name, ping)
        }
    }
}

// MARK: - Settings View (matches Android SettingsFragment exactly)

struct SettingsView: View {
    @EnvironmentObject var hostStore: HostStore
    @Environment(\.dismiss) private var dismiss
    @State private var prefs = StreamPreferences.load()
    @State private var bitrateText = ""
    @State private var showResetAlert = false
    @State private var showLanguageInfo = false
    @State private var psnLoggedIn = PsnTokenStore.shared.hasTokens
    /// Bumped when cloud ping results are saved so datacenter pickers reload from `SecureStore`.
    @State private var datacenterStoreRevision = 0
    @State private var showDonationPaywall = false
    /// CloudStation: app language ("ar" / "en") and sound mute; both also read outside SwiftUI.
    @AppStorage("cs.lang") private var csLang = "ar"
    @AppStorage("cs.audioMuted") private var csAudioMuted = false
    @AppStorage("cs.direct") private var csDirect = true
    @AppStorage("cs.autoOpenPS4") private var csAutoOpenPS4 = true
    @AppStorage("cs.orient") private var csOrient = "auto"

    var body: some View {
        Form {
            // 0. CloudStation options: language, sound, quality
            cloudStationSection

            // 1. Support
            if !DonationStore.productIDs.isEmpty {
                supportSection
            }

            // 2. General
            generalSection

            // 3. Remote Play Settings
            remotePlaySection

            // 4. Cloud Settings (shared across cloud library + catalog)
            cloudSettingsSection

            // 5. Cloud Game Library (PSCloud)
            cloudLibrarySection

            // 4. Cloud Game Catalog (PSNow)
            cloudCatalogSection

            // 5. Reset
            resetSection

            // 6. About
            aboutSection
        }
        .navigationTitle(csT("Settings"))
        .navigationBarTitleDisplayMode(.inline)
        .environment(\.layoutDirection, csLang == "ar" ? .rightToLeft : .leftToRight)
        .onAppear {
            bitrateText = prefs.bitrate > 0 ? "\(prefs.bitrate)" : ""
            psnLoggedIn = PsnTokenStore.shared.hasTokens
            datacenterStoreRevision += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .cloudDatacentersDidUpdate)) { _ in
            datacenterStoreRevision += 1
        }
    }

    // MARK: - 0. CloudStation options

    private var cloudStationSection: some View {
        Section {
            Picker(selection: $csLang) {
                Text("العربية").tag("ar")
                Text("English").tag("en")
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(csT("Language"))
                    Text(csT("Changes the language of the whole app"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: $csAudioMuted) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(csT("Mute sound"))
                    Text(csT("Turns off the game sound on this device"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: $csDirect) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(csT("Direct connection"))
                    Text(csT("Faster stream between the two phones. Each phone sees the other's internet address."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: $prefs.lowQuality) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(csT("Low quality"))
                    Text(csT("540p, 30 fps, 2.5 Mbps: smoother on a slow connection"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .onChange(of: prefs.lowQuality) { _ in prefs.save() }

            Toggle(isOn: $csAutoOpenPS4) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(csT("Open CloudStation on the PS4 automatically"))
                    Text(csT("When a controller connects during play"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(csT("Screen orientation"))
                Picker("", selection: $csOrient) {
                    Text(csT("Automatic")).tag("auto")
                    Text(csT("Portrait")).tag("portrait")
                    Text(csT("Landscape")).tag("landscape")
                }
                .pickerStyle(.segmented)
                Text(csT("Games always play in landscape"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .onChange(of: csOrient) { _ in AppOrientationLock.refreshFromSettings() }

            Button {
                CloudStationGate.shared.openPicker()
            } label: {
                Text(csT("Switch account"))
            }
        } header: {
            Text(csT("Stream options"))
        }
    }

    // MARK: - 1. General

    private var generalSection: some View {
        Section {
            // Account
            NavigationLink {
                AccountView(isLoggedIn: $psnLoggedIn)
                    .environmentObject(hostStore)
            } label: {
                HStack {
                    Text(csT("Account"))
                    Spacer()
                    Text(psnLoggedIn ? "Signed In" : "Not Signed In")
                        .foregroundColor(psnLoggedIn ? .green : .secondary)
                        .font(.subheadline)
                }
            }

            // Registered Consoles
            NavigationLink {
                RegisteredHostsView(hostStore: hostStore)
            } label: {
                HStack {
                    Text(csT("Registered Consoles"))
                    Spacer()
                    Text("\(hostStore.registeredHosts.count)")
                        .foregroundColor(.secondary)
                }
            }

            // Swap Cross/Moon (wired)
            Toggle(isOn: $prefs.swapCrossMoon) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(csT("Swap Cross/Moon and Box/Pyramid Buttons"))
                    Text(csT("Swap face buttons if default mapping is incorrect (e.g. for 8BitDo controllers)"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .onChange(of: prefs.swapCrossMoon) { _ in prefs.save() }

            Toggle(isOn: $prefs.rumbleEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(csT("Rumble"))
                    Text(csT("Play console rumble on this device (Core Haptics on supported iPhones; legacy vibrate otherwise)"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .onChange(of: prefs.rumbleEnabled) { _ in prefs.save() }

            if prefs.rumbleEnabled {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(csT("Rumble Intensity"))
                        Spacer()
                        Text("\(prefs.rumbleIntensity)%")
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: Binding(
                            get: { Double(prefs.rumbleIntensity) },
                            set: { prefs.rumbleIntensity = StreamPreferences.clampRumbleIntensity(Int($0.rounded())) }
                        ),
                        in: 0...500,
                        step: 10,
                        onEditingChanged: { editing in if !editing { prefs.save() } }
                    )
                    Text(csT("Scales vibration strength; 100% matches the console"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Toggle(isOn: $prefs.adaptiveTriggersEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(csT("Adaptive Triggers"))
                    Text(csT("DualSense adaptive-trigger resistance (physical DualSense only)"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .onChange(of: prefs.adaptiveTriggersEnabled) { _ in prefs.save() }

            Picker(selection: $prefs.motionSource) {
                ForEach(MotionSource.allCases) { source in
                    Text(source.label).tag(source)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(csT("Gyro / Motion"))
                    Text(csT("Motion sensors sent to the console for gyro aiming"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .onChange(of: prefs.motionSource) { _ in prefs.save() }

            Toggle(isOn: $prefs.touchHapticsEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(csT("Touch Haptics"))
                    Text(csT("Light haptic feedback when using on-screen controls"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .onChange(of: prefs.touchHapticsEnabled) { _ in prefs.save() }

            if showWorkInProgressGeneralSettings {
                Toggle(isOn: $prefs.logVerbose) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(csT("Verbose Logging"))
                        Text(csT("Warning: This logs a LOT! Don't enable for regular use."))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .onChange(of: prefs.logVerbose) { _ in prefs.save() }

                VStack(alignment: .leading, spacing: 2) {
                    Text(csT("Session Logs"))
                    Text(csT("Collected log files from previous sessions for debugging"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        } header: {
            Text(csT("General"))
        }
    }

    // MARK: - 1.5 Support

    private var supportSection: some View {
        Section {
            Button {
                showDonationPaywall = true
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(csT("Support CloudStation-4"))
                        .foregroundColor(.primary)
                    Text(csT("Donate to support development. Thank you for using CloudStation-4."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .sheet(isPresented: $showDonationPaywall) {
                DonationPaywallView()
            }
        } header: {
            Text(csT("Support"))
        }
    }

    // MARK: - 2. Remote Play Settings

    private var remotePlaySection: some View {
        Section {
            // Resolution (4 options: 360p, 540p, 720p, 1080p)
            Picker(csT("Resolution"), selection: $prefs.resolutionIndex) {
                ForEach(0..<kResolutions.count, id: \.self) { i in
                    Text(kResolutions[i].label).tag(i)
                }
            }
            .onChange(of: prefs.resolutionIndex) { _ in prefs.save() }

            // FPS
            Picker(csT("FPS"), selection: $prefs.fps) {
                Text(csT("30")).tag(30)
                Text(csT("60")).tag(60)
            }
            .onChange(of: prefs.fps) { _ in prefs.save() }

            // Bitrate (with validation 2000-50000, matches Android)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(csT("Bitrate"))
                    Spacer()
                    TextField(csT("Auto") + " (\(prefs.autoBitrate))", text: $bitrateText)
                        .textFieldStyle(.plain)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 120)
                        .keyboardType(.numberPad)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color(.tertiarySystemFill))
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                        .onChange(of: bitrateText) { newValue in
                            if newValue.isEmpty {
                                prefs.bitrate = 0
                            } else if let val = Int(newValue) {
                                prefs.bitrate = val
                            }
                            prefs.save()
                        }
                }
                if prefs.bitrate > 0 && (prefs.bitrate < 2000 || prefs.bitrate > 50000) {
                    Text(csT("Valid range: 2000 - 50000 kbps"))
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }

            // Codec (default H.265, matches Android)
            Picker(csT("Codec"), selection: $prefs.codec) {
                Text(csT("H.264")).tag(0)
                Text(csT("H.265 (PS5 only)")).tag(1)
            }
            .onChange(of: prefs.codec) { _ in prefs.save() }
        } header: {
            Text(csT("Remote Play Settings"))
        }
    }

    // MARK: - 3. Cloud Game Library (PSCloud)

    private var cloudLibrarySection: some View {
        Section {
            // Resolution
            Picker(csT("Resolution"), selection: $prefs.cloudResolutionPscloud) {
                ForEach(kCloudResolutionsPscloud, id: \.value) { r in
                    Text(r.label).tag(r.value)
                }
            }
            .onChange(of: prefs.cloudResolutionPscloud) { _ in prefs.save() }

            // Datacenter
            datacenterPicker(
                selection: $prefs.cloudDatacenterPscloud,
                serviceType: "pscloud"
            )

            cloudBitrateSlider(
                bitrateKbps: $prefs.cloudBitratePscloud,
                label: "Bitrate"
            )
        } header: {
            Text(csT("Owned Games (PS5)"))
        }
    }

    // MARK: - Cloud Settings (shared)

    private var cloudSettingsSection: some View {
        Section {
            // Game language (manual override, stored separately from the
            // auto-detected catalog locale). Shared across cloud library +
            // catalog, so it lives in its own section above both.
            languagePicker()
        } header: {
            Text(csT("Cloud Settings"))
        } footer: {
            Text(csT("Language availability depends on your datacenter's region."))
        }
        // Full caveat shown as a popup only when a specific language is chosen,
        // keeping the inline section short.
        .alert(csT("Game Language"), isPresented: $showLanguageInfo) {
            Button(csT("OK"), role: .cancel) { }
        } message: {
            Text(csT("Not all regions support every language. A language only works on datacenters that offer it — if your chosen language isn't applied, pick a datacenter in a matching region."))
        }
    }

    // MARK: - 4. Cloud Game Catalog (PSNow)

    private var cloudCatalogSection: some View {
        Section {
            // Resolution
            Picker(csT("Resolution"), selection: $prefs.cloudResolutionPsnow) {
                ForEach(kCloudResolutionsPsnow, id: \.value) { r in
                    Text(r.label).tag(r.value)
                }
            }
            .onChange(of: prefs.cloudResolutionPsnow) { _ in prefs.save() }

            // Datacenter
            datacenterPicker(
                selection: $prefs.cloudDatacenterPsnow,
                serviceType: "psnow"
            )

            cloudBitrateSlider(
                bitrateKbps: $prefs.cloudBitratePsnow,
                label: "Bitrate"
            )
        } header: {
            Text(csT("Streamable Games (PS3/PS4)"))
        }
    }

    private func cloudBitrateSlider(bitrateKbps: Binding<Int>, label: String) -> some View {
        CloudBitrateSlider(bitrateKbps: bitrateKbps, label: label, onCommit: { prefs.save() })
    }

    // MARK: - Datacenter Picker Helper

    private func datacenterPicker(selection: Binding<String>, serviceType: String) -> some View {
        let datacenters = CloudDatacenterStore.loadDatacenters(for: serviceType)
        return Picker(csT("Datacenter"), selection: selection) {
            Text(csT("Auto (Best Ping)")).tag("Auto")
            ForEach(datacenters, id: \.name) { dc in
                let pingText = dc.ping > 0 ? "\(dc.ping)ms" : "—"
                Text("\(dc.name) (\(pingText))").tag(dc.name)
            }
        }
        .id("\(serviceType)-\(datacenterStoreRevision)")
        .onChange(of: selection.wrappedValue) { _ in prefs.save() }
    }

    // MARK: - Game Language Picker Helper

    /// Human-readable name for a cloud-language locale. Display names are the
    /// platform's responsibility; the locale list itself comes from libchiaki.
    private static func cloudLanguageName(_ locale: String) -> String {
        switch locale {
        case "en-US": return "English"
        case "en-GB": return "English (UK)"
        case "de-DE": return "Deutsch"
        case "fr-FR": return "Français"
        case "fi-FI": return "Suomi"
        case "it-IT": return "Italiano"
        case "es-ES": return "Español"
        case "nl-NL": return "Nederlands"
        case "pt-BR": return "Português (BR)"
        case "ja-JP": return "日本語"
        case "ko-KR": return "한국어"
        default: return locale
        }
    }

    private func languagePicker() -> some View {
        // Show every supported language (datacenter language support can't be
        // reliably enumerated). The manual pick is stored separately from the
        // auto-detected catalog locale and never auto-changes the datacenter;
        // the user picks a matching datacenter themselves.
        let supported = PyluxCloudCatalog.supportedCloudLanguages()
        let catalogLocale = CloudLocaleSettings.stored.isEmpty ? "en-US" : CloudLocaleSettings.stored
        let current = prefs.cloudGameLanguage
        let selection = Binding<String>(
            // Empty override selects "Auto"; an unknown value also falls back to Auto.
            get: { (current.isEmpty || supported.contains(current)) ? current : "" },
            set: { newValue in
                prefs.cloudGameLanguage = newValue
                prefs.save()
                // Surface the datacenter caveat only when overriding to a
                // specific language (Auto needs no warning).
                if !newValue.isEmpty { showLanguageInfo = true }
            }
        )
        return Picker(csT("Game Language"), selection: selection) {
            Text(csT("Auto") + " (\(catalogLocale))").tag("")
            ForEach(supported, id: \.self) { loc in
                Text("\(Self.cloudLanguageName(loc)) (\(loc))").tag(loc)
            }
        }
        .id("lang-\(datacenterStoreRevision)")
    }

    // MARK: - 5. Reset

    private var resetSection: some View {
        Section {
            Button(role: .destructive) {
                showResetAlert = true
            } label: {
                HStack {
                    Image(systemName: "trash")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(csT("Reset All Data"))
                        Text(csT("Wipes registered consoles, account credentials, and all settings"))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        } header: {
            Text(csT("Reset"))
        }
        .alert(csT("Reset All Data?"), isPresented: $showResetAlert) {
            Button(csT("Reset Everything"), role: .destructive) {
                SecureStore.shared.clearAll()
                hostStore.registeredHosts = []
                hostStore.manualHosts = []
                hostStore.psnHosts = []
                prefs = StreamPreferences()
                prefs.save()
            }
            Button(csT("Cancel"), role: .cancel) {}
        } message: {
            Text(csT("This will permanently delete all registered consoles, account credentials, and saved settings. This cannot be undone."))
        }
    }

    // MARK: - 6. About

    private var aboutSection: some View {
        Section {
            HStack {
                Text(csT("Version"))
                Spacer()
                Text(String(cString: pylux_version_string()))
                    .foregroundColor(.secondary)
            }
            NavigationLink(destination: LicenseView()) {
                Text(csT("License & Disclaimer"))
            }
        } header: {
            Text(csT("About"))
        } footer: {
            Text(csT("© 2026 Krg. Based on Pylux and chiaki-ng."))
        }
    }

}

private struct CloudBitrateSlider: View {
    @Binding var bitrateKbps: Int
    let label: String
    let onCommit: () -> Void

    var body: some View {
        let mbpsBinding = Binding<Double>(
            get: { Double(bitrateKbps) / 1000.0 },
            set: { newValue in
                bitrateKbps = StreamPreferences.clampCloudBitrateKbps(Int(newValue * 1000))
            }
        )
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(label)
                Spacer()
                Text("\(Int(mbpsBinding.wrappedValue.rounded())) Mbps")
                    .foregroundStyle(.secondary)
            }
            Slider(
                value: mbpsBinding,
                in: 2...200,
                step: 1,
                onEditingChanged: { editing in
                    if !editing { onCommit() }
                }
            )
        }
    }
}

// MARK: - Registered Hosts list (matches Android's SettingsRegisteredHostsFragment)

struct RegisteredHostsView: View {
    @ObservedObject var hostStore: HostStore
    @State private var hostPendingDelete: RegisteredHost?

    var body: some View {
        Group {
            if hostStore.registeredHosts.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "gamecontroller")
                        .font(.system(size: 48))
                        .foregroundColor(.secondary.opacity(0.5))
                    Text(csT("No consoles registered."))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Text(csT("Register a console from the Remote Play tab."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(hostStore.registeredHosts) { host in
                        HStack(spacing: 12) {
                            Image(systemName: "gamecontroller.fill")
                                .font(.title2)
                                .foregroundColor(.accentColor)
                                .frame(width: 36)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(host.serverNickname ?? "Unknown Console")
                                    .font(.headline)
                                Text(host.serverMacString)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .monospaced()
                            }

                            Spacer()

                            Button {
                                hostPendingDelete = host
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.vertical, 4)
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle(csT("Registered Consoles"))
        .navigationBarTitleDisplayMode(.inline)
        .alert(
            "Remove Console?",
            isPresented: Binding(
                get: { hostPendingDelete != nil },
                set: { if !$0 { hostPendingDelete = nil } }
            ),
            presenting: hostPendingDelete
        ) { host in
            Button(csT("Remove"), role: .destructive) {
                hostStore.deleteRegisteredHost(host)
                hostPendingDelete = nil
            }
            Button(csT("Cancel"), role: .cancel) {
                hostPendingDelete = nil
            }
        } message: { host in
            Text("All saved credentials for \"\(host.serverNickname ?? "Unknown")\" will be permanently deleted — including registration keys and encryption keys. You will need to re-register to connect again.")
        }
    }
}

// MARK: - Account View

struct AccountView: View {
    @EnvironmentObject var hostStore: HostStore
    @Binding var isLoggedIn: Bool

    @State private var onlineId: String = SecureStore.shared.onlineId
    @State private var isLoggingIn: Bool = false
    @State private var loginError: String?
    @State private var showLogoutConfirm: Bool = false
    @State private var showWebView: Bool = false
    
    // Manual login (xbgamestream) state
    @State private var showManualLogin: Bool = false
    @State private var loginCode: String = ""
    @State private var loginStatus: String = ""
    @State private var codeReady: Bool = false
    @State private var browserOpened: Bool = false
    
    private let loginService = PyluxLoginService.shared

    var body: some View {
        Form {
            if isLoggedIn {
                loggedInSection
            } else {
                signInSection
            }
        }
        .navigationTitle(csT("Account"))
        .navigationBarTitleDisplayMode(.inline)
        .alert(csT("Sign Out?"), isPresented: $showLogoutConfirm) {
            Button(csT("Sign Out"), role: .destructive) { signOut() }
            Button(csT("Cancel"), role: .cancel) {}
        } message: {
            Text(csT("You will need to sign in again to use online features and auto-registration."))
        }
        .sheet(isPresented: $showWebView) {
            if let url = loginService.buildOAuthURL() {
                LoginWebViewContainer(url: url) { npsso in
                    showWebView = false
                    handleNpsso(npsso)
                }
            }
        }
        .sheet(isPresented: $showManualLogin, onDismiss: {
            // Reset manual login state on dismiss
            loginCode = ""
            loginStatus = ""
            codeReady = false
            browserOpened = false
        }) {
            manualLoginSheet
                .onAppear {
                    if !codeReady {
                        startManualLogin()
                    }
                }
        }
    }

    // MARK: - Logged in

    private var loggedInSection: some View {
        Group {
            Section {
                HStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(Color.accentColor.opacity(0.15))
                            .frame(width: 44, height: 44)
                        Image(systemName: "person.fill")
                            .font(.system(size: 20))
                            .foregroundColor(.accentColor)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(onlineId.isEmpty ? "Account" : onlineId)
                            .font(.headline)
                        Text(csT("Signed in"))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.title3)
                }
                .padding(.vertical, 4)
            } header: {
                Text(csT("Signed In"))
            }

            Section {
                Button(role: .destructive) {
                    showLogoutConfirm = true
                } label: {
                    HStack {
                        Image(systemName: "rectangle.portrait.and.arrow.right")
                        Text(csT("Sign Out"))
                    }
                }
            } footer: {
                Text(csT("Signing out removes your account tokens from this device. Your registered consoles will remain."))
            }
        }
    }

    // MARK: - Sign in

    private var signInSection: some View {
        Group {
            Section {
                Text(csT("Sign in with your account to discover consoles, enable auto-registration, and access Internet Play."))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .padding(.vertical, 2)
            } header: {
                Text(csT("Account"))
            }

            Section {
                Button {
                    showWebView = true
                } label: {
                    HStack {
                        Spacer()
                        Image(systemName: "arrow.right.circle.fill")
                        Text(csT("Login"))
                            .fontWeight(.semibold)
                        Spacer()
                    }
                }
                .disabled(isLoggingIn)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                
                Button {
                    showManualLogin = true
                } label: {
                    HStack {
                        Spacer()
                        Image(systemName: "keyboard")
                        Text(csT("Manual Login"))
                        Spacer()
                    }
                }
                .disabled(isLoggingIn)
                .buttonStyle(.bordered)
                .controlSize(.large)
                
                if isLoggingIn {
                    HStack {
                        ProgressView()
                            .scaleEffect(0.8)
                            .padding(.trailing, 6)
                        Text(csT("Signing in..."))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                }
            } header: {
                Text(csT("Sign In"))
            } footer: {
                if let error = loginError {
                    Text(error)
                        .foregroundColor(.red)
                } else {
                    Text(csT("Login opens a browser to sign in. If that doesn't work, try Manual Login."))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    // MARK: - Actions

    private func handleNpsso(_ npsso: String) {
        isLoggingIn = true
        loginError = nil
        
        Task.detached {
            let success = PsnTokenManager.shared.exchangeNpssoForTokens(npsso)
            
            await MainActor.run {
                isLoggingIn = false
                if success {
                    isLoggedIn = true
                    onlineId = SecureStore.shared.onlineId
                    hostStore.refreshPsnHosts()
                } else {
                    loginError = "Sign in failed. Please try again."
                }
            }
        }
    }
    
    // MARK: - Manual Login (xbgamestream flow)
    
    private var manualLoginSheet: some View {
        NavigationStack {
            Form {
                Section {
                    if codeReady {
                        HStack {
                            Spacer()
                            Text(loginCode)
                                .font(.system(size: 36, weight: .bold, design: .monospaced))
                                .tracking(4)
                                .foregroundColor(.accentColor)
                            Spacer()
                        }
                        .padding(.vertical, 8)
                    } else {
                        HStack {
                            Spacer()
                            ProgressView()
                            Spacer()
                        }
                        .padding(.vertical, 8)
                    }
                } header: {
                    Text(csT("Login Code"))
                } footer: {
                    Text(csT("Enter this code on the website to link your account."))
                        .font(.caption)
                }
                
                Section {
                    Text(loginStatus)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                } header: {
                    Text(csT("Status"))
                }
                
                Section {
                    Button {
                        openBrowser()
                    } label: {
                        HStack {
                            Image(systemName: "safari")
                            Text(csT("Open Browser"))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .disabled(!codeReady)
                    .buttonStyle(.borderedProminent)
                    
                    if browserOpened {
                        Button {
                            checkStatus()
                        } label: {
                            HStack {
                                Image(systemName: "checkmark.circle")
                                Text(csT("Check Status"))
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                    }
                } header: {
                    Text(csT("Actions"))
                } footer: {
                    Text("1. Tap 'Open Browser' to visit the login page\n2. Sign in and enter the code shown above\n3. Return here and tap 'Check Status'")
                        .font(.caption)
                }
            }
            .navigationTitle(csT("Manual Login"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(csT("Cancel")) {
                        showManualLogin = false
                    }
                }
            }
        }
    }
    
    private func startManualLogin() {
        loginCode = loginService.generateLoginCode()
        loginStatus = "Generating code..."
        
        Task.detached {
            let success = await self.loginService.createCode(self.loginCode)
            
            await MainActor.run {
                if success {
                    self.codeReady = true
                    self.loginStatus = "Code ready — tap 'Open Browser' to continue"
                } else {
                    self.loginStatus = "Failed to generate code. Please try again."
                }
            }
        }
    }
    
    private func openBrowser() {
        guard let url = loginService.getLoginURL(code: loginCode) else {
            loginStatus = "Failed to generate login URL"
            return
        }
        
        UIApplication.shared.open(url)
        browserOpened = true
        loginStatus = "Waiting for login... Tap 'Check Status' after signing in"
    }
    
    private func checkStatus() {
        loginStatus = "Checking login status..."
        
        Task.detached {
            if let npsso = await self.loginService.checkTokenStatus(self.loginCode) {
                await MainActor.run {
                    self.loginStatus = "Login successful!"
                    self.showManualLogin = false
                    self.handleNpsso(npsso)
                }
            } else {
                await MainActor.run {
                    self.loginStatus = "Not logged in yet. Complete the login in your browser, then try again."
                }
            }
        }
    }

    private func signOut() {
        PsnTokenStore.shared.clearTokens()
        SecureStore.shared.npsso = ""
        isLoggedIn = false
        onlineId = ""
        hostStore.psnHosts = []
        
        // Clear WebView cache and cookies
        let dataStore = WKWebsiteDataStore.default()
        let dataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        dataStore.fetchDataRecords(ofTypes: dataTypes) { records in
            dataStore.removeData(ofTypes: dataTypes, for: records) {
                os_log(.info, log: settingsLog, "Cleared WebView cache and cookies on sign out")
            }
        }
    }
}
