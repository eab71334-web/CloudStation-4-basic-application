// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Pylux app entry + CloudStation-4 access-code gate (code screen, heartbeat, ban/delete kick).

import CryptoKit
import Network
import Security
import SwiftUI
import AVFoundation
import GameController
import Darwin
import PhotosUI
import CoreImage
import UIKit

/// Server address (no trailing slash). Used by the gate and by the relay.
private let csServerBase = "https://cloudstation-server.onrender.com"

@main
struct PyluxApp: App {
    @UIApplicationDelegateAdaptor(PyluxAppDelegate.self) private var appDelegate
    @StateObject private var gate = CloudStationGate.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if gate.showPicker {
                    ProfilePickerView()
                } else if gate.isAuthorized {
                    ContentView()
                        .overlay(alignment: .bottomLeading) { RemoteOverlay() }
                } else {
                    CodeGateView()
                }
            }
            .environmentObject(gate)
            .onChange(of: scenePhase) { newPhase in
                gate.scenePhaseChanged(newPhase)
            }
            .onOpenURL { url in
                guard url.scheme == "cloudstation4" else { return }
                if url.host == "host" {
                    // setup QR from the admin app: keep the host key and open Host mode, which checks everything
                    let key = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                        .queryItems?.first(where: { $0.name == "key" })?.value?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !key.isEmpty {
                        CsKeychain.set("hostKey", key)
                        gate.openHostSetup = true
                    }
                } else {
                    gate.pendingPlay = true
                }
            }
            .sheet(isPresented: $gate.openHostSetup) { HostModeView(autoCheck: true) }
        }
    }
}

// MARK: - Gate

extension Notification.Name {
    /// Posted when the server banned / deleted this user or revoked the code.
    static let cloudStationRevoked = Notification.Name("cloudStationRevoked")
}

@MainActor
final class CloudStationGate: ObservableObject {
    static let shared = CloudStationGate()

    /// Your deployed server (no trailing slash).
    static let serverURL = csServerBase
    private static let tokenKey = "cloudstation.token"

    @Published private(set) var isAuthorized: Bool
    /// PS5-style "who is playing?" screen: shown at launch when accounts are saved on this phone.
    @Published var showPicker = !CsProfiles.load().isEmpty
    @Published private(set) var isChecking = false
    @Published private(set) var muted = false
    @Published var errorMessage: String?
    @Published private(set) var remoteStatus = ""
    @Published var remoteLaunch: RemoteLaunch?
    @Published private(set) var hostState = ""
    @Published private(set) var queuePosition = 0
    @Published var turnAlert = false
    /// Seconds of play time left when the status was received (nil = unlimited).
    @Published private(set) var remainingBase: Int?
    private(set) var remainingStamp = Date()
    @Published private(set) var rttMs = 0
    @Published var timeWarning = false
    private var warned = false
    private var autoStartDone = false
    /// Set by a cloudstation4://play link (admin app): start the PlayStation as soon as it is available.
    var pendingPlay = false
    /// Set by a cloudstation4://host link (setup QR): open Host mode and run the setup check.
    @Published var openHostSetup = false
    private var turnShown = false
    @Published private(set) var remoteActive = false
    /// Console credentials received from the host (used later to add the console to Pylux).
    private(set) var remoteConsole: RemoteConsole?
    private var remoteProxy: RelayClientProxy?

    private var sessionId: Int?
    private var pingTask: Task<Void, Never>?
    private var isStreaming = false

    private var token: String? {
        get { UserDefaults.standard.string(forKey: Self.tokenKey) }
        set {
            if let v = newValue {
                UserDefaults.standard.set(v, forKey: Self.tokenKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.tokenKey)
            }
        }
    }

    private var deviceId: String {
        UIDevice.current.identifierForVendor?.uuidString ?? "ios-unknown"
    }

    private var lastPadSignal = Date.distantPast

    /// A Bluetooth / USB controller was connected to this phone during a stream: the CloudStation app on the PS4
    /// opens and shows its "who's playing?" screen for the new player.
    private func controllerConnected() {
        guard remoteActive, UserDefaults.standard.object(forKey: "cs.autoOpenPS4") as? Bool ?? true,
              Date().timeIntervalSince(lastPadSignal) > 15 else { return }
        lastPadSignal = Date()
        Task { _ = await self.requestTwoPlayer(event: "pad2") }
    }

    private init() {
        isAuthorized = UserDefaults.standard.string(forKey: Self.tokenKey) != nil
        if isAuthorized {
            Task { await self.validateOnLaunch() }
        }
        NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
            self?.controllerConnected()
        }
    }

    // MARK: Public

    func redeem(code: String) async {
        errorMessage = nil
        isChecking = true
        defer { isChecking = false }
        let clean = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let (status, obj) = await request(
            "/api/redeem",
            body: ["code": clean, "deviceId": deviceId],
            auth: false
        ) else {
            errorMessage = csT("No connection")
            return
        }
        if status == 200, let t = obj["token"] as? String {
            resetForNewAccount()
            token = t
            muted = (obj["muted"] as? Bool) ?? false
            isAuthorized = true
            showPicker = false
            startReporting()
            await checkMe()   // learns the account name and saves it on the profiles screen
        } else {
            errorMessage = (obj["error"] as? String) ?? "Error"
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        guard isAuthorized else { return }
        switch phase {
        case .active:
            startReporting()
        case .background:
            stopReporting()
        default:
            break
        }
    }

    // MARK: Remote session (stream through the CloudStation relay)

    func startRemote() async {
        guard isAuthorized, !remoteActive else { return }
        remoteStatus = csT("Looking for a free host…")
        guard let (st, obj) = await request("/api/connect") else {
            remoteStatus = csT("No connection")
            return
        }
        if st == 503 { remoteStatus = csT("No host available right now"); return }
        if st == 402 { remoteStatus = csT("Your play time is over"); await checkMe(); return }
        guard st == 200, let ticket = obj["ticket"] as? String else {
            remoteStatus = (obj["error"] as? String) ?? "Error"
            return
        }
        guard let (cst, cobj) = await request("/api/console/\(ticket)", method: "GET"), cst == 200 else {
            remoteStatus = csT("The host has no console registered yet")
            return
        }
        guard let tok = token else { return }
        let proxy = RelayClientProxy()
        proxy.onClosed = { [weak self] reason in
            Task { @MainActor in self?.remoteClosed(reason) }
        }
        do {
            try proxy.start(token: tok, ticket: ticket)
        } catch {
            remoteStatus = csT("Could not open the local ports")
            return
        }
        remoteProxy = proxy
        let console = RemoteConsole(json: cobj)
        remoteConsole = console
        remoteActive = true
        if addRemoteConsoleToPylux(console) {
            remoteStatus = csT("Starting the game…")
            openStream(console)
        } else {
            remoteStatus = csT("Connected, but the console could not be added to the list")
        }
    }

    private func openStream(_ c: RemoteConsole) {
        guard let registKey = csDataFromHex(c.registKeyHex),
              let rpKey = csDataFromHex(c.rpKeyHex) else { return }
        let prefs = StreamPreferences.load()
        let res = prefs.resolution
        let info = StreamConnectInfo(
            host: "127.0.0.1",
            ps5: c.target >= 1000000,
            registKey: registKey,
            morning: rpKey,
            videoWidth: UInt32(res.width),
            videoHeight: UInt32(res.height),
            videoMaxFps: UInt32(min(prefs.effectiveFps, 30)),   // lighter stream: the relay path adds delay
            videoBitrate: UInt32(prefs.lowQuality ? prefs.effectiveBitrate : (prefs.bitrate > 0 ? prefs.bitrate : 4000)),
            videoCodec: prefs.codec
        )
        remoteLaunch = RemoteLaunch(info: info, gameName: c.gameName, titleId: c.titleId)
    }

    // MARK: Availability and waiting queue

    func refreshStatus() async {
        guard isAuthorized, !remoteActive else { return }
        guard let (status, obj) = await request("/api/status", method: "GET"), status == 200 else { return }
        applyStatus(obj)
        // Right after the code is entered the PlayStation opens by itself (not on a host phone).
        if !autoStartDone || pendingPlay {
            autoStartDone = true
            pendingPlay = false
            if hostState == "available", CsKeychain.migrated("hostKey", legacy: "cs.hostKey").isEmpty {
                await startRemote()
                return
            }
        }
        if queuePosition > 0 && hostState == "available" {
            if !turnShown {
                turnShown = true
                turnAlert = true
            }
        } else {
            turnShown = false
        }
    }

    func joinQueue() async {
        if let (status, obj) = await request("/api/queue/join"), status == 200 { applyStatus(obj) }
    }

    func leaveQueue() async {
        if let (status, obj) = await request("/api/queue/leave"), status == 200 { applyStatus(obj) }
    }

    private func applyStatus(_ obj: [String: Any]) {
        hostState = (obj["state"] as? String) ?? ""
        queuePosition = (obj["queued"] as? Bool) == true ? ((obj["position"] as? Int) ?? 0) : 0
    }

    func stopRemote() {
        remoteProxy?.stop()
        remoteProxy = nil
        remoteActive = false
        remoteStatus = ""
        removeRemoteConsoleFromPylux()
    }

    /// Adds the host's PS4 (credentials received from the server) to Pylux's list as a manual console
    /// at 127.0.0.1, which is where the local relay proxy listens.
    private func addRemoteConsoleToPylux(_ c: RemoteConsole) -> Bool {
        guard let store = HostStore.current,
              let mac = csDataFromHex(c.macHex), mac.count == 6,
              let registKey = csDataFromHex(c.registKeyHex),
              let rpKey = csDataFromHex(c.rpKeyHex) else { return false }
        let reg = RegisteredHost(
            target: c.target,
            serverMac: mac,
            serverNickname: c.nickname,
            rpRegistKey: registKey,
            rpKeyType: c.rpKeyType,
            rpKey: rpKey
        )
        store.addRegisteredHost(reg)
        guard let saved = store.registeredHosts.first(where: { $0.serverMacString == reg.serverMacString }) else {
            return false
        }
        for m in store.manualHosts where m.host == "127.0.0.1" {
            store.deleteManualHost(m)
        }
        store.addManualHost(ManualHost(host: "127.0.0.1", registeredHostId: saved.id))
        return true
    }

    private func removeRemoteConsoleFromPylux() {
        guard let store = HostStore.current else { return }
        for m in store.manualHosts where m.host == "127.0.0.1" {
            store.deleteManualHost(m)
        }
    }

    private func remoteClosed(_ reason: String) {
        remoteProxy?.stop()
        remoteProxy = nil
        remoteActive = false
        removeRemoteConsoleFromPylux()
        if reason == "access revoked" {
            revoke(message: csT("Your access was suspended"))
        } else {
            remoteStatus = "Remote session ended (\(reason))"
        }
    }

    // MARK: Reporting
    // While idle the app only checks every 20s that the user is still allowed (ban / delete).
    // While a stream is running it also keeps a session open on the server (hours played).

    /// Called by StreamSession when a stream starts.
    func streamStarted() {
        guard isAuthorized else { return }
        isStreaming = true
        if sessionId == nil {
            Task { await self.beginSession() }
        }
    }

    /// Called by StreamSession when a stream stops (safe to call more than once).
    func streamStopped() {
        isStreaming = false
        endSession()
    }

    private func startReporting() {
        guard isAuthorized, pingTask == nil else { return }
        pingTask = Task { [weak self] in
            guard let self = self else { return }
            while !Task.isCancelled {
                await self.tick()
                try? await Task.sleep(nanoseconds: 20_000_000_000)
            }
        }
    }

    private func stopReporting() {
        pingTask?.cancel()
        pingTask = nil
        endSession()
    }

    private func tick() async {
        if isStreaming {
            await ping()
        } else {
            await checkMe()
        }
    }

    private func endSession() {
        guard let sid = sessionId else { return }
        sessionId = nil
        Task { _ = await self.request("/api/session/end", body: ["sessionId": sid]) }
    }

    private func revokeMessage(_ obj: [String: Any]) -> String {
        (obj["error"] as? String) == "banned" ? csT("Your access was suspended") : csT("Access removed")
    }

    private func beginSession() async {
        guard sessionId == nil else { return }
        guard let (status, obj) = await request("/api/session/start") else { return }
        if status == 401 || status == 403 {
            revoke(message: revokeMessage(obj))
            return
        }
        if status == 200, isStreaming { sessionId = obj["sessionId"] as? Int }
    }

    func applyRemaining(_ obj: [String: Any]) {
        if let r = obj["remaining"] as? Int {
            remainingBase = r
            remainingStamp = Date()
            if r > 300 { warned = false }
            if r <= 300 && r > 0 && !warned && remoteActive { warned = true; timeWarning = true }
        } else if obj.keys.contains("remaining") {
            remainingBase = nil
        }
    }

    /// Seconds left right now, counted down locally between server updates.
    var remainingNow: Int? {
        guard let b = remainingBase else { return nil }
        return max(0, b - Int(Date().timeIntervalSince(remainingStamp)))
    }

    private func ping() async {
        guard let sid = sessionId else {
            await beginSession()
            return
        }
        let t0 = Date()
        guard let (status, obj) = await request("/api/session/ping", body: ["sessionId": sid]) else { return }
        rttMs = Int(Date().timeIntervalSince(t0) * 1000)
        applyRemaining(obj)
        if status == 401 || status == 403 {
            revoke(message: revokeMessage(obj))
            return
        }
        if status == 200 { muted = (obj["muted"] as? Bool) ?? false }
    }

    private func checkMe() async {
        guard let (status, obj) = await request("/api/me", method: "GET") else { return }
        if status == 401 || status == 403 {
            revoke(message: revokeMessage(obj))
        } else if status == 200 {
            muted = (obj["muted"] as? Bool) ?? false
            applyRemaining(obj)
            if let t = token, let n = obj["name"] as? String, !n.isEmpty {
                CsProfiles.upsert(CsProfile(name: n, token: t))
            }
        }
    }

    /// Clears the state of the previous account before another one starts.
    private func resetForNewAccount() {
        pingTask?.cancel()
        pingTask = nil
        sessionId = nil
        isStreaming = false
        hostState = ""
        queuePosition = 0
        turnAlert = false
        remainingBase = nil
        timeWarning = false
        warned = false
        autoStartDone = false
        errorMessage = nil
    }

    /// "Two players": asks the PS4 (through the host phone) to open the CloudStation app. Returns a message for the screen.
    /// Asks the host phone to start this game on the PS4 (through the PS4 agent).
    func requestLaunch(_ titleId: String) async -> String {
        guard let (status, _) = await request("/api/launch", body: ["titleId": titleId]) else { return csT("No connection") }
        if status == 200 { return csT("Opening the game on the PS4…") }
        if status == 409 { return csT("Press Play first, then try again.") }
        return csT("Error") + " \(status)"
    }

    func requestTwoPlayer(event: String = "") async -> String {
        guard let (status, obj) = await request("/api/twoplayer", body: event.isEmpty ? [:] : ["event": event]) else { return csT("No connection") }
        if status == 200 { return csT("Signal sent. The PS4 opens CloudStation-4 in a moment.") }
        if status == 409 { return csT("Press Play first, then try again.") }
        return (obj["error"] as? String) ?? "Error"
    }

    /// The profiles screen: pick which saved account plays.
    func openPicker() {
        guard !CsProfiles.load().isEmpty else { return }
        pingTask?.cancel()
        pingTask = nil
        showPicker = true
    }

    func select(_ p: CsProfile) async {
        if token != p.token {
            resetForNewAccount()
            token = p.token
            muted = false
            isAuthorized = true
        }
        showPicker = false
        startReporting()
        await checkMe()
    }

    private func validateOnLaunch() async {
        await checkMe()
        if isAuthorized { startReporting() }
    }

    /// Server said the user is banned/deleted: clear the token, stop everything, show the code screen.
    private func revoke(message: String?) {
        pingTask?.cancel()
        pingTask = nil
        sessionId = nil
        isStreaming = false
        if let t = token { CsProfiles.remove(token: t) }
        token = nil
        errorMessage = message
        isAuthorized = false
        showPicker = !CsProfiles.load().isEmpty
        NotificationCenter.default.post(name: .cloudStationRevoked, object: nil)
    }

    // MARK: HTTP

    private func request(
        _ path: String,
        method: String = "POST",
        body: [String: Any] = [:],
        auth: Bool = true
    ) async -> (Int, [String: Any])? {
        guard let url = URL(string: Self.serverURL + path) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 60 // free Render instances can take ~50s to wake up
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if auth, let t = token {
            req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
        }
        if method != "GET" {
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            return (code, obj)
        } catch {
            return nil
        }
    }
}

// MARK: - Code entry screen

struct CodeGateView: View {
    @EnvironmentObject private var gate: CloudStationGate
    @State private var code = ""
    @State private var showHostMode = false
    @State private var showGuide = false
    @AppStorage("cs.lang") private var csLang = "ar"

    private let bg = Color(red: 0.06, green: 0.06, blue: 0.09)
    private let blue = Color(red: 0.0, green: 0.62, blue: 0.89)

    var body: some View {
        ZStack {
            bg.ignoresSafeArea()
            VStack(spacing: 20) {
                Image("PyluxLogo")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(height: 140)

                TextField(csT("Access Code"), text: $code)
                    .textInputAutocapitalization(.characters)
                    .disableAutocorrection(true)
                    .multilineTextAlignment(.center)
                    .font(.system(size: 20, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(14)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(12)

                if let e = gate.errorMessage {
                    Text(e)
                        .foregroundColor(.red)
                        .font(.footnote)
                }

                Button {
                    Task { await gate.redeem(code: code) }
                } label: {
                    Group {
                        if gate.isChecking {
                            ProgressView()
                        } else {
                            Text(csT("Enter")).font(.system(size: 17, weight: .semibold))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .foregroundColor(.white)
                    .background(blue)
                    .cornerRadius(24)
                }
                .disabled(gate.isChecking || code.trimmingCharacters(in: .whitespaces).isEmpty)

                Button(csT("Host mode")) { showHostMode = true }
                    .font(.footnote)
                    .foregroundColor(.gray)
                    .padding(.top, 12)

                HStack(spacing: 24) {
                    Button(csLang == "ar" ? "English" : "العربية") {
                        csLang = (csLang == "ar") ? "en" : "ar"
                    }
                    Button(csLang == "ar" ? "📖 دليل الاستخدام" : "📖 Guide") { showGuide = true }
                }
                .font(.footnote)
                .foregroundColor(blue)

                Text("© 2026 Krg")
                    .font(.caption2)
                    .foregroundColor(.gray)
            }
            .padding(28)
        }
        .sheet(isPresented: $showGuide) { CsGuideView() }
        .environment(\.layoutDirection, csLang == "ar" ? .rightToLeft : .leftToRight)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showHostMode) { HostModeView() }
    }
}


// MARK: - Relay protocol
// Binary frame: [type:1][id:2 big-endian][payload]. The server forwards frames untouched.
// The host (iPhone next to the PS4) talks to the PS4 (TCP 9295 + UDP 9296); the client proxy listens on
// 127.0.0.1 (same ports) so Pylux can connect to "127.0.0.1" as if it were the console.

private enum RelayFrameType: UInt8 {
    case tcpOpen = 1, tcpData = 2, tcpClose = 3, udpData = 4, direct = 5
}

private func relayFrame(_ type: RelayFrameType, id: UInt16, payload: Data = Data()) -> Data {
    var d = Data()
    d.append(type.rawValue)
    d.append(UInt8(id >> 8))
    d.append(UInt8(id & 0xFF))
    d.append(payload)
    return d
}

private func parseRelayFrame(_ d: Data) -> (RelayFrameType, UInt16, Data)? {
    guard d.count >= 3, let t = RelayFrameType(rawValue: d[d.startIndex]) else { return nil }
    let id = (UInt16(d[d.startIndex + 1]) << 8) | UInt16(d[d.startIndex + 2])
    return (t, id, d.subdata(in: (d.startIndex + 3)..<d.endIndex))
}

private func csHexString(_ d: Data) -> String {
    d.map { String(format: "%02x", $0) }.joined()
}

private func csDataFromHex(_ hex: String) -> Data? {
    let chars = Array(hex)
    guard !chars.isEmpty, chars.count % 2 == 0 else { return nil }
    var out = Data()
    var i = 0
    while i < chars.count {
        guard let b = UInt8(String(chars[i...i + 1]), radix: 16) else { return nil }
        out.append(b)
        i += 2
    }
    return out
}

private func relayWsURL(_ path: String) -> URL? {
    URL(string: csServerBase.replacingOccurrences(of: "https://", with: "wss://") + path)
}

/// Thin wrapper around URLSessionWebSocketTask.
private final class RelaySocket: @unchecked Sendable {
    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var closed = false
    var onBinary: ((Data) -> Void)?
    var onText: (([String: Any]) -> Void)?
    var onClose: ((String) -> Void)?

    func connect(url: URL, headers: [String: String]) {
        var req = URLRequest(url: url)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let s = URLSession(configuration: .default)
        session = s
        let t = s.webSocketTask(with: req)
        task = t
        t.maximumMessageSize = 1 << 20
        t.resume()
        receiveLoop()
    }

    private func receiveLoop() {
        task?.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let error):
                let reasonData = self.task?.closeReason
                let reason = reasonData.flatMap { String(data: $0, encoding: .utf8) } ?? error.localizedDescription
                self.finish(reason)
            case .success(let msg):
                switch msg {
                case .data(let d):
                    self.onBinary?(d)
                case .string(let str):
                    if let data = str.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        self.onText?(obj)
                    }
                @unknown default:
                    break
                }
                self.receiveLoop()
            }
        }
    }

    func send(_ data: Data) {
        task?.send(.data(data)) { _ in }
    }

    func close() {
        closed = true
        task?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
    }

    private func finish(_ reason: String) {
        guard !closed else { return }
        closed = true
        onClose?(reason)
    }
}

// MARK: Direct path between the two phones
// The stream (UDP) goes phone to phone when the networks allow it; the server only introduces them
// (relay frame type 5) and stays as the fallback. Same wire format as the Android app:
//   punch  "CSP" + kind(1 ping, 2 pong) + token[8]
//   data   "CSD" + 0 + token[8] + id[2] + payload

private final class CsDirect: @unchecked Sendable {
    static var enabled: Bool { UserDefaults.standard.object(forKey: "cs.direct") as? Bool ?? true }

    private let q: DispatchQueue            // the owner's queue: everything below runs on it
    let token: Data
    private var fd: Int32 = -1
    private var reader: DispatchSourceRead?
    private var ticker: DispatchSourceTimer?
    private var candidates: [sockaddr_in] = []
    private var peer: sockaddr_in?
    private var lastPong = Date.distantPast
    private var started = Date()
    private var ticks = 0
    private var stunId = Data()
    private var mapped: String?
    private var announce: (([String]) -> Void)?
    private var wasAlive = false
    var onData: ((UInt16, Data) -> Void)?
    var onState: ((Bool) -> Void)?

    init(queue: DispatchQueue, token: Data) {
        self.q = queue
        self.token = token
    }

    static func newToken() -> Data { Data((0..<8).map { _ in UInt8.random(in: 0...255) }) }

    /// The message of relay frame type 5.
    static func message(token: Data, candidates: [String]) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["t": csHexString(token), "c": candidates])) ?? Data()
    }

    static func parse(_ d: Data) -> (Data, [String])? {
        guard let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let t = (o["t"] as? String).flatMap({ csDataFromHex($0) }), t.count == 8,
              let c = o["c"] as? [String] else { return nil }
        return (t, Array(c.prefix(8)))
    }

    /// Opens the socket, learns this phone's addresses, then calls `announce` once with them.
    func start(announce: @escaping ([String]) -> Void) {
        fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
        var size: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        var any = sockaddr_in()
        any.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        any.sin_family = sa_family_t(AF_INET)
        let bound = withUnsafePointer(to: &any) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { Darwin.close(fd); fd = -1; return }
        self.announce = announce
        started = Date()
        let descriptor = fd
        let r = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: q)
        r.setEventHandler { [weak self] in self?.receive() }
        r.setCancelHandler { Darwin.close(descriptor) }
        r.resume()
        reader = r
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.2, repeating: 0.2)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        ticker = t
        askStun()
    }

    func add(_ list: [String]) {
        for c in list {
            let parts = c.split(separator: ":")
            guard parts.count == 2, let port = UInt16(parts[1]), port > 0 else { continue }
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = port.bigEndian
            guard inet_pton(AF_INET, String(parts[0]), &a.sin_addr) == 1 else { continue }
            candidates.append(a)
        }
    }

    private var alive: Bool { peer != nil && Date().timeIntervalSince(lastPong) < 2.0 }

    /// Sends over the direct path; false means "use the server".
    func send(_ id: UInt16, _ payload: Data) -> Bool {
        guard fd >= 0, alive, let to = peer else { return false }
        var d = Data([0x43, 0x53, 0x44, 0])
        d.append(token)
        d.append(UInt8(id >> 8))
        d.append(UInt8(id & 0xFF))
        d.append(payload)
        return sendRaw(d, to)
    }

    func close() {
        ticker?.cancel()
        ticker = nil
        if let r = reader { r.cancel() } else if fd >= 0 { Darwin.close(fd) }
        reader = nil
        fd = -1
        if wasAlive { wasAlive = false; onState?(false) }
    }

    @discardableResult
    private func sendRaw(_ d: Data, _ to: sockaddr_in) -> Bool {
        var a = to
        let n = d.withUnsafeBytes { buf in
            withUnsafePointer(to: &a) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return n == d.count
    }

    private func punch(_ kind: UInt8, _ to: sockaddr_in) {
        var d = Data([0x43, 0x53, 0x50, kind])
        d.append(token)
        sendRaw(d, to)
    }

    private func tick() {
        ticks += 1
        if announce != nil, mapped != nil || Date().timeIntervalSince(started) > 1.5 { publish() }
        if let p = peer {
            if ticks % 3 == 0 { punch(1, p) }
        } else if Date().timeIntervalSince(started) > 20 {
            CsDiag.log("direct: no path between the phones, staying on the server")
            close()
            return
        } else {
            for c in candidates { punch(1, c) }
        }
        if alive != wasAlive {
            wasAlive = alive
            CsDiag.log(wasAlive ? "direct: connected phone to phone" : "direct: lost, back to the server")
            onState?(wasAlive)
        }
    }

    private func publish() {
        guard let done = announce else { return }
        announce = nil
        var list = localAddresses()
        if let m = mapped { list.append(m) }
        CsDiag.log("direct: \(list.count) addresses, public \(mapped == nil ? "unknown" : "found")")
        done(list)
    }

    private func receive() {
        var buf = [UInt8](repeating: 0, count: 65536)
        while fd >= 0 {
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) }
            }
            if n <= 0 { return }
            handle(Data(buf[0..<n]), from)
        }
    }

    private func handle(_ d: Data, _ from: sockaddr_in) {
        let b = [UInt8](d.prefix(4))
        guard b.count == 4 else { return }
        if b[0] == 0x01, b[1] == 0x01 { stunReply(d); return }
        guard b[0] == 0x43, b[1] == 0x53, d.count >= 12, d.subdata(in: 4..<12) == token else { return }
        if b[2] == 0x50 {
            if b[3] == 1 {
                punch(2, from)
                if peer == nil { candidates.append(from) }   // a NAT may use a port nobody announced
            } else if b[3] == 2 {
                peer = from
                lastPong = Date()
            }
        } else if b[2] == 0x44, d.count >= 14 {
            let id = (UInt16(d[12]) << 8) | UInt16(d[13])
            onData?(id, d.subdata(in: 14..<d.count))
        }
    }

    // STUN (RFC 5389): asks a public server which address this phone has on the internet.
    private func askStun() {
        stunId = Data((0..<12).map { _ in UInt8.random(in: 0...255) })
        var request = Data([0x00, 0x01, 0x00, 0x00, 0x21, 0x12, 0xA4, 0x42])
        request.append(stunId)
        DispatchQueue.global().async { [weak self] in
            var hints = addrinfo()
            hints.ai_family = AF_INET
            hints.ai_socktype = SOCK_DGRAM
            var res: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo("stun.l.google.com", "19302", &hints, &res) == 0, let first = res, let sa = first.pointee.ai_addr else { return }
            let server = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            freeaddrinfo(res)
            self?.q.async {
                guard let self = self, self.fd >= 0 else { return }
                self.sendRaw(request, server)
            }
        }
    }

    private func stunReply(_ d: Data) {
        let b = [UInt8](d)
        guard b.count >= 20, Data(b[8..<20]) == stunId else { return }
        var i = 20
        while i + 4 <= b.count {
            let type = Int(b[i]) << 8 | Int(b[i + 1])
            let length = Int(b[i + 2]) << 8 | Int(b[i + 3])
            if type == 0x0020, length >= 8, i + 12 <= b.count, b[i + 5] == 1 {
                let port = (Int(b[i + 6]) << 8 | Int(b[i + 7])) ^ 0x2112
                let ip = [b[i + 8] ^ 0x21, b[i + 9] ^ 0x12, b[i + 10] ^ 0xA4, b[i + 11] ^ 0x42]
                mapped = ip.map(String.init).joined(separator: ".") + ":\(port)"
                return
            }
            i += 4 + (length + 3) / 4 * 4
        }
    }

    private func localAddresses() -> [String] {
        var me = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &me) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        let port = UInt16(bigEndian: me.sin_port)
        var out: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return out }
        defer { freeifaddrs(list) }
        var cur = list
        while let c = cur {
            cur = c.pointee.ifa_next
            guard let sa = c.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let flags = Int32(c.pointee.ifa_flags)
            if flags & IFF_UP == 0 || flags & IFF_LOOPBACK != 0 { continue }
            let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            if let text = inet_ntoa(a.sin_addr) { out.append(String(cString: text) + ":\(port)") }
        }
        return Array(out.prefix(6))
    }
}

// MARK: Host side (runs on the iPhone next to the PS4)

final class RelayHost: @unchecked Sendable {
    private let q = DispatchQueue(label: "cs.relay.host")
    private var socket: RelaySocket?
    private let ps4Host: String
    private let hostKey: String
    private var tcp: [UInt16: NWConnection] = [:]
    private var udp: [UInt16: NWConnection] = [:]
    private var direct: CsDirect?
    private var stopped = true
    var onStatus: ((String) -> Void)?

    init(ps4Host: String, hostKey: String) {
        self.ps4Host = ps4Host
        self.hostKey = hostKey
    }

    func start() {
        q.async {
            self.stopped = false
            self.connect()
        }
    }

    func stop() {
        q.async {
            self.stopped = true
            self.socket?.close()
            self.socket = nil
            self.closeAll()
            self.onStatus?(csT("Stopped"))
        }
    }

    private var tcpBytes = 0, udpOut = 0, udpIn = 0
    private func connect() {
        CsDiag.log("relay: connecting to server")
        guard !stopped, let url = relayWsURL("/ws/host") else { return }
        let s = RelaySocket()
        socket = s
        s.onBinary = { [weak self] d in self?.q.async { self?.handleFrame(d) } }
        s.onText = { [weak self] obj in self?.q.async { self?.handleControl(obj) } }
        s.onClose = { [weak self] reason in self?.q.async { self?.closedByServer(reason) } }
        onStatus?(csT("Connecting to server…"))
        s.connect(url: url, headers: ["x-host-key": hostKey])
    }

    private func closedByServer(_ reason: String) {
        socket = nil
        closeAll()
        CsDiag.log("relay: server connection closed (\(reason)) tcp=\(tcpBytes)B udpOut=\(udpOut) udpIn=\(udpIn)")
        guard !stopped else { return }
        onStatus?("Disconnected (\(reason)). Retrying…")
        q.asyncAfter(deadline: .now() + 5) { [weak self] in self?.connect() }
    }

    private func handleControl(_ obj: [String: Any]) {
        switch obj["type"] as? String {
        case "hello":
            CsDiag.log("relay: online (hello)")
            onStatus?(csT("Online, waiting for a player"))
        case "client_connected":
            CsDiag.log("relay: player connected")
            tcpBytes = 0; udpOut = 0; udpIn = 0
            closeAll()
            onStatus?("Player connected: \(obj["name"] as? String ?? "")")
        case "client_left":
            CsDiag.log("relay: player left")
            closeAll()
            onStatus?(csT("Online, waiting for a player"))
        default:
            break
        }
    }

    private func handleFrame(_ data: Data) {
        guard let (type, id, payload) = parseRelayFrame(data) else { return }
        switch type {
        case .tcpOpen:
            openTCP(id)
        case .tcpData:
            tcp[id]?.send(content: payload, completion: .contentProcessed { _ in })
        case .tcpClose:
            tcp[id]?.cancel()
            tcp[id] = nil
        case .udpData:
            sendUDP(id, payload)
        case .direct:
            answerDirect(payload)
        }
    }

    /// The player offers a direct path: answer with this phone's addresses (unless turned off in Settings).
    private func answerDirect(_ payload: Data) {
        guard CsDirect.enabled, let (token, theirs) = CsDirect.parse(payload) else { return }
        direct?.close()
        let d = CsDirect(queue: q, token: token)
        direct = d
        d.onData = { [weak self] id, data in self?.sendUDP(id, data) }
        d.start { [weak self, weak d] mine in
            self?.socket?.send(relayFrame(.direct, id: 0, payload: CsDirect.message(token: token, candidates: mine)))
            d?.add(theirs)
        }
    }

    private func openTCP(_ id: UInt16) {
        let c = NWConnection(host: NWEndpoint.Host(ps4Host), port: 9295, using: .tcp)
        tcp[id] = c
        CsDiag.log("tcp#\(id): opening \(ps4Host):9295")
        c.stateUpdateHandler = { [weak self] st in
            guard let self = self else { return }
            switch st {
            case .ready: CsDiag.log("tcp#\(id): connected to PS4")
            case .waiting(let e): CsDiag.log("tcp#\(id): waiting \(e)")
            case .failed, .cancelled:
                CsDiag.log("tcp#\(id): ended \(st)")
                self.q.async {
                    if self.tcp[id] === c {
                        self.tcp[id] = nil
                        self.socket?.send(relayFrame(.tcpClose, id: id))
                    }
                }
            default:
                break
            }
        }
        c.start(queue: q)
        receiveTCP(c, id)
    }

    private func receiveTCP(_ c: NWConnection, _ id: UInt16) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let d = data, !d.isEmpty {
                if self.tcpBytes == 0 { CsDiag.log("tcp#\(id): first reply from PS4 (\(d.count)B)") }
                self.tcpBytes += d.count
                self.socket?.send(relayFrame(.tcpData, id: id, payload: d))
            }
            if isComplete || error != nil {
                c.cancel()
                return
            }
            self.receiveTCP(c, id)
        }
    }

    private func sendUDP(_ id: UInt16, _ payload: Data) {
        let c: NWConnection
        if let existing = udp[id] {
            c = existing
        } else {
            c = NWConnection(host: NWEndpoint.Host(ps4Host), port: 9296, using: .udp)
            udp[id] = c
            c.start(queue: q)
            receiveUDP(c, id)
        }
        if udpOut == 0 { CsDiag.log("udp#\(id): first packet to PS4:9296") }
        udpOut += 1
        c.send(content: payload, completion: .contentProcessed { _ in })
    }

    private func receiveUDP(_ c: NWConnection, _ id: UInt16) {
        c.receiveMessage { [weak self] data, _, _, error in
            guard let self = self else { return }
            if let d = data, !d.isEmpty {
                if self.udpIn == 0 { CsDiag.log("udp#\(id): first packet from PS4") }
                self.udpIn += 1
                if self.direct?.send(id, d) != true {
                    self.socket?.send(relayFrame(.udpData, id: id, payload: d))
                }
            }
            if error != nil { return }
            self.receiveUDP(c, id)
        }
    }

    private func closeAll() {
        direct?.close()
        direct = nil
        for (_, c) in tcp { c.cancel() }
        for (_, c) in udp { c.cancel() }
        tcp.removeAll()
        udp.removeAll()
    }
}

// MARK: Client side (runs on the remote player's phone)

final class RelayClientProxy: @unchecked Sendable {
    private let q = DispatchQueue(label: "cs.relay.client")
    private let socket = RelaySocket()
    private var tcpListener: NWListener?
    private var udpListener: NWListener?
    private var tcp: [UInt16: NWConnection] = [:]
    private var udp: [UInt16: NWConnection] = [:]
    private var nextId: UInt16 = 1
    private var direct: CsDirect?
    private var stopped = false
    private var tcpIn = 0, udpIn = 0
    var onClosed: ((String) -> Void)?

    func start(token: String, ticket: String) throws {
        let loopback = NWEndpoint.Host.ipv4(IPv4Address.loopback)

        let tcpParams = NWParameters.tcp
        tcpParams.allowLocalEndpointReuse = true
        tcpParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: loopback, port: NWEndpoint.Port(rawValue: 9295)!)
        let tl = try NWListener(using: tcpParams)
        tl.newConnectionHandler = { [weak self] conn in self?.q.async { self?.acceptTCP(conn) } }
        tl.stateUpdateHandler = { st in CsDiag.log("player tcp 9295 listener: \(st)") }
        tl.start(queue: q)
        tcpListener = tl

        let udpParams = NWParameters.udp
        udpParams.allowLocalEndpointReuse = true
        udpParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: loopback, port: NWEndpoint.Port(rawValue: 9296)!)
        let ul = try NWListener(using: udpParams)
        ul.newConnectionHandler = { [weak self] conn in self?.q.async { self?.acceptUDP(conn) } }
        ul.stateUpdateHandler = { st in CsDiag.log("player udp 9296 listener: \(st)") }
        ul.start(queue: q)
        udpListener = ul

        CsDiag.log("player: connecting to relay")
        guard let url = relayWsURL("/ws/client?ticket=\(ticket)") else { return }
        socket.onBinary = { [weak self] d in self?.q.async { self?.handleFrame(d) } }
        socket.onClose = { [weak self] reason in self?.q.async { self?.finish(reason) } }
        socket.onText = { [weak self] obj in
            if obj["type"] as? String == "ready" { self?.q.async { self?.offerDirect() } }
        }
        socket.connect(url: url, headers: ["Authorization": "Bearer \(token)"])
    }

    func stop() {
        q.async {
            self.stopped = true
            self.socket.close()
            self.shutdownLocal()
        }
    }

    private func offerDirect() {
        guard CsDirect.enabled, !stopped, direct == nil else { return }
        let token = CsDirect.newToken()
        let d = CsDirect(queue: q, token: token)
        direct = d
        d.onData = { [weak self] id, data in self?.deliverUDP(id, data) }
        d.onState = { up in CsNet.direct = up }
        d.start { [weak self] mine in
            self?.socket.send(relayFrame(.direct, id: 0, payload: CsDirect.message(token: token, candidates: mine)))
        }
    }

    private func deliverUDP(_ id: UInt16, _ payload: Data) {
        CsNet.bytesIn += payload.count
        if udpIn == 0 { CsDiag.log("player: first udp from PS4") }
        udpIn += 1
        udp[id]?.send(content: payload, completion: .contentProcessed { _ in })
    }

    private func finish(_ reason: String) {
        guard !stopped else { return }
        stopped = true
        CsDiag.log("player: relay closed (\(reason))")
        shutdownLocal()
        onClosed?(reason)
    }

    private func shutdownLocal() {
        direct?.close()
        direct = nil
        CsNet.direct = false
        tcpListener?.cancel()
        udpListener?.cancel()
        tcpListener = nil
        udpListener = nil
        for (_, c) in tcp { c.cancel() }
        for (_, c) in udp { c.cancel() }
        tcp.removeAll()
        udp.removeAll()
    }

    private func allocId() -> UInt16 {
        nextId = nextId == UInt16.max ? 1 : nextId + 1
        return nextId
    }

    // Frames coming from the host (PS4 -> player)
    private func handleFrame(_ data: Data) {
        guard let (type, id, payload) = parseRelayFrame(data) else { return }
        switch type {
        case .tcpData:
            CsNet.bytesIn += payload.count
            if tcpIn == 0 { CsDiag.log("player: first tcp data from PS4 (\(payload.count)B)") }
            tcpIn += payload.count
            tcp[id]?.send(content: payload, completion: .contentProcessed { _ in })
        case .tcpClose:
            CsDiag.log("player: tcp#\(id) closed by host")
            closeTCP(id, notify: false)
        case .udpData:
            deliverUDP(id, payload)
        case .direct:
            if let (token, theirs) = CsDirect.parse(payload), token == direct?.token { direct?.add(theirs) }
        case .tcpOpen:
            break
        }
    }

    // Local TCP connections from Pylux (player -> PS4)
    private func acceptTCP(_ conn: NWConnection) {
        let id = allocId()
        CsDiag.log("player: stream app opened tcp#\(id)")
        tcp[id] = conn
        conn.stateUpdateHandler = { [weak self] st in
            if case .failed = st { self?.q.async { self?.closeTCP(id, notify: true) } }
        }
        conn.start(queue: q)
        socket.send(relayFrame(.tcpOpen, id: id))
        receiveTCP(conn, id)
    }

    private func receiveTCP(_ conn: NWConnection, _ id: UInt16) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let d = data, !d.isEmpty {
                self.socket.send(relayFrame(.tcpData, id: id, payload: d))
            }
            if isComplete || error != nil {
                self.closeTCP(id, notify: true)
                return
            }
            self.receiveTCP(conn, id)
        }
    }

    private func closeTCP(_ id: UInt16, notify: Bool) {
        guard let c = tcp[id] else { return }
        tcp[id] = nil
        c.cancel()
        if notify { socket.send(relayFrame(.tcpClose, id: id)) }
    }

    // Local UDP datagrams from Pylux (one flow per source port)
    private func acceptUDP(_ conn: NWConnection) {
        let id = allocId()
        CsDiag.log("player: stream app opened udp#\(id)")
        udp[id] = conn
        conn.start(queue: q)
        receiveUDP(conn, id)
    }

    private func receiveUDP(_ conn: NWConnection, _ id: UInt16) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self = self else { return }
            if let d = data, !d.isEmpty {
                if self.direct?.send(id, d) != true {
                    self.socket.send(relayFrame(.udpData, id: id, payload: d))
                }
            }
            if error != nil { return }
            self.receiveUDP(conn, id)
        }
    }
}

// MARK: - Console credentials delivered by the host

struct RemoteConsole {
    var nickname: String
    var macHex: String
    var target: Int
    var registKeyHex: String
    var rpKeyHex: String
    var rpKeyType: Int
    var gameName: String
    var titleId: String

    init(json: [String: Any]) {
        gameName = (json["gameName"] as? String) ?? ""
        titleId = (json["titleId"] as? String) ?? ""
        nickname = (json["nickname"] as? String) ?? "PS4"
        macHex = (json["mac"] as? String) ?? ""
        target = (json["target"] as? Int) ?? 0
        registKeyHex = (json["registKey"] as? String) ?? ""
        rpKeyHex = (json["rpKey"] as? String) ?? ""
        rpKeyType = (json["rpKeyType"] as? Int) ?? 0
    }
}

// MARK: - Keychain (host key, Account ID, lock code)

enum CsKeychain {
    private static func query(_ name: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "cloudstation4",
         kSecAttrAccount as String: name]
    }

    static func get(_ name: String) -> String? {
        var q = query(name)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func set(_ name: String, _ value: String) {
        SecItemDelete(query(name) as CFDictionary)
        guard !value.isEmpty else { return }
        var q = query(name)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    /// Older versions kept the value in UserDefaults: move it into the Keychain.
    static func migrated(_ name: String, legacy: String) -> String {
        if let v = get(name) { return v }
        if let old = UserDefaults.standard.string(forKey: legacy), !old.isEmpty {
            set(name, old)
            UserDefaults.standard.removeObject(forKey: legacy)
            return old
        }
        return ""
    }

    private static func digest(_ pin: String, _ salt: String) -> String {
        var data = Data((salt + pin).utf8)
        for _ in 0..<50000 { data = Data(SHA256.hash(data: data)) }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    static var hasPin: Bool { return Self.get("lockHash") != nil }

    /// Arabic-Indic and Persian digits become 0-9, and spaces are dropped, so the same code always matches.
    static func normalized(_ pin: String) -> String {
        let from = Array("٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹")
        let to = Array("01234567890123456789")
        return String(pin.trimmingCharacters(in: .whitespacesAndNewlines).map { c in
            if let i = from.firstIndex(of: c) { return to[i] }
            return c
        })
    }

    static func setPin(_ pin: String) {
        let salt = UUID().uuidString
        set("lockSalt", salt)
        set("lockHash", digest(normalized(pin), salt))
    }

    static func checkPin(_ pin: String) -> Bool {
        guard let salt = get("lockSalt"), let want = get("lockHash") else { return false }
        // the raw text is tried too, for a code that was saved before digits were normalized
        return digest(normalized(pin), salt) == want || digest(pin, salt) == want
    }

    /// Forgot the lock code: wipes the lock code AND the saved host key / Account ID, so nobody gets the secrets.
    static func resetHostMode() {
        for k in ["lockSalt", "lockHash", "hostKey", "accountId"] { set(k, "") }
        UserDefaults.standard.removeObject(forKey: "cs.lockUntil")
    }
}

// MARK: - Running game card, then the stream

struct RemoteLaunch: Identifiable {
    let id = UUID()
    let info: StreamConnectInfo
    let gameName: String
    let titleId: String
}

struct RemoteLaunchView: View {
    let launch: RemoteLaunch
    @State private var streaming = false

    private var coverURL: URL? {
        guard !launch.titleId.isEmpty else { return nil }
        return URL(string: "https://store.playstation.com/store/api/chihiro/00_09_000/titlecontainer/US/en/999/\(launch.titleId)_00/image")
    }

    var body: some View {
        if streaming {
            StreamView(connectInfo: launch.info)
        } else {
            ZStack {
                Color(red: 0.01, green: 0.04, blue: 0.09).ignoresSafeArea()
                VStack(spacing: 18) {
                    AsyncImage(url: coverURL) { image in
                        image.resizable().scaledToFit()
                    } placeholder: {
                        Image("PyluxLogo").resizable().scaledToFit()
                    }
                    .frame(width: 220, height: 220)
                    Text(launch.gameName.isEmpty ? csT("PlayStation") : launch.gameName)
                        .font(.title2.bold())
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                    Text(csT("Starting…"))
                        .foregroundColor(Color(red: 0.0, green: 0.62, blue: 0.89))
                }
                .padding(24)
            }
            .task {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                streaming = true
            }
        }
    }
}

// MARK: - Remote button (shown on the main screen)

struct RemoteOverlay: View {
    @EnvironmentObject private var gate: CloudStationGate
    @ObservedObject private var diag = CsDiag.shared
    @State private var showHost = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if gate.remoteActive { CsHud(gate: gate) }
            if !gate.remoteStatus.isEmpty {
                Text(gate.remoteStatus)
                    .font(.caption2)
                    .foregroundColor(.white)
                    .padding(6)
                    .background(Color.black.opacity(0.6))
                    .cornerRadius(8)
                Text(diag.text)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(6)
                    .background(Color.black.opacity(0.6))
                    .cornerRadius(8)
                    .onTapGesture { UIPasteboard.general.string = diag.text }
            }
            HStack(spacing: 8) {
                if gate.remoteActive {
                    Button {
                        gate.stopRemote()
                    } label: {
                        Label(csT("Stop remote"), systemImage: "stop.fill")
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Color(red: 0.0, green: 0.62, blue: 0.89))
                            .cornerRadius(20)
                    }
                }
                Button {
                    showHost = true
                } label: {
                    Text("Host")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.white.opacity(0.18))
                        .cornerRadius(20)
                }
            }
        }
        .padding(16)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await gate.refreshStatus()
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
        .alert("جاء دورك", isPresented: $gate.turnAlert) {
            Button("العب الآن") { Task { await gate.startRemote() } }
            Button("لا", role: .cancel) { Task { await gate.leaveQueue() } }
        } message: {
            Text("البلايستيشن متاح الآن")
        }
        .sheet(isPresented: $showHost) { HostModeView() }
        .fullScreenCover(item: $gate.remoteLaunch, onDismiss: { gate.stopRemote() }) { RemoteLaunchView(launch: $0) }
    }
}

// MARK: - Host mode screen (for the owner's iPhone next to the PS4)

@MainActor
final class HostModeModel: ObservableObject {
    /// One shared instance so hosting keeps running after the Host screen is closed.
    static let shared = HostModeModel()

    @Published var status = csT("Stopped")
    @Published var consoleStatus = ""
    @Published var running = false
    private var host: RelayHost?
    private var gameWatcher: Task<Void, Never>?
    private(set) var ps4State = "offline"

    func start(hostKey: String, ps4Host: String) {
        stop()
        let h = RelayHost(ps4Host: ps4Host, hostKey: hostKey)
        h.onStatus = { [weak self] s in
            Task { @MainActor in self?.status = s }
        }
        host = h
        running = true
        UIApplication.shared.isIdleTimerDisabled = true
        CsKeepAlive.start()
        CsDiag.log("hosting started for \(ps4Host)")
        h.start()
        ps4State = "offline"
        uploadConsole(hostKey: hostKey, ps4Host: ps4Host)
        HostStore.current?.setDiscoveryActive(true)
        gameWatcher = Task { [weak self] in
            var last = ""
            var lastSeen = Date()
            var beats = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self = self, !Task.isCancelled else { continue }
                beats += 1
                // players' requests (open a game, second pad): fetched as long as hosting runs, not only while the screen is open
                Task { await self.runCommands(hostKey: hostKey, ip: ps4Host) }
                var st = "offline"
                var game = ""
                if let found = HostStore.current?.discoveredHosts.first(where: { $0.hostAddr == ps4Host }) {
                    lastSeen = Date()
                    st = found.state.rawValue == 2 ? "standby" : "ready"
                    game = "\(found.runningAppTitleId ?? "")|\(found.runningAppName ?? "")"
                } else if Date().timeIntervalSince(lastSeen) < 15 {
                    continue
                }
                let now = "\(st)|\(game)"
                if now != last || beats % 6 == 0 {
                    last = now
                    self.ps4State = st
                    self.uploadConsole(hostKey: hostKey, ps4Host: ps4Host)
                }
            }
        }
    }

    /// Gives the PSN login to the server (kept encrypted with the host key) so it can read the game list.
    func linkPsn(hostKey: String, npsso: String) async -> String {
        guard let url = URL(string: csServerBase + "/host/psn"),
              let data = try? JSONSerialization.data(withJSONObject: ["npsso": npsso]) else { return "Error" }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(hostKey, forHTTPHeaderField: "x-host-key")
        req.httpBody = data
        do {
            let (body, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            if code == 200, (obj["ok"] as? Bool) == true { return "Done: \(obj["count"] as? Int ?? 0) games found" }
            return "Failed: \(obj["error"] as? String ?? "code \(code)")"
        } catch {
            return csT("Could not reach the server")
        }
    }

    /// The PS4 address the owner saved from the admin app (empty when none).
    func savedPs4Ip(hostKey: String) async -> String {
        guard let url = URL(string: csServerBase + "/host/config") else { return "" }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        req.setValue(hostKey, forHTTPHeaderField: "x-host-key")
        guard let (body, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return "" }
        return obj["ps4Ip"] as? String ?? ""
    }

    /// The server's view of this host (nil when the server cannot be reached or the key is wrong).
    func hostConfig(hostKey: String) async -> (ps4Ip: String, registered: Bool)? {
        guard let url = URL(string: csServerBase + "/host/config") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        req.setValue(hostKey, forHTTPHeaderField: "x-host-key")
        guard let (body, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return nil }
        return (obj["ps4Ip"] as? String ?? "", obj["registered"] as? Bool ?? false)
    }

    /// A PIN and Account ID sent from the admin app (nil when nothing is waiting).
    func registerJob(hostKey: String) async -> (pin: String, account: String)? {
        guard let url = URL(string: csServerBase + "/host/register-job") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        req.setValue(hostKey, forHTTPHeaderField: "x-host-key")
        guard let (body, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let pin = obj["pin"] as? String, !pin.isEmpty else { return nil }
        return (pin, obj["accountId"] as? String ?? "")
    }

    /// True when the admin app asked this phone to look for the PS4 on its network.
    /// Commands from players (for example "openApp"): the PS4 opens the CloudStation app through the agent.
    func runCommands(hostKey: String, ip: String) async {
        guard !ip.isEmpty, let url = URL(string: csServerBase + "/host/commands") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue(hostKey, forHTTPHeaderField: "x-host-key")
        guard let (body, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let cmds = obj["commands"] as? [String] else { return }
        for c in cmds {
            if c == "openApp" {
                let r = await csAgentFetch(ip: ip, path: "/launch/BREW00791", max: 4000)
                CsDiag.log("openApp -> " + (r.flatMap { String(data: $0, encoding: .utf8) } ?? "agent did not answer"))
            } else if c == "pad2" {
                try? await Task.sleep(nanoseconds: 3_000_000_000)   // let the app come to the front first
                let r = await csAgentFetch(ip: ip, path: "/event/pad2", max: 4000)
                CsDiag.log("pad2 -> " + (r.flatMap { String(data: $0, encoding: .utf8) } ?? "agent did not answer"))
            } else if c.hasPrefix("launch:") {
                let id = String(c.dropFirst(7))
                guard id.range(of: "^[A-Z]{4}[0-9]{5}$", options: .regularExpression) != nil else { continue }
                Task {
                    // the PS4 may still be waking from rest mode: try a few times
                    for attempt in 1...5 {
                        if let r = await csAgentFetch(ip: ip, path: "/launch/\(id)", max: 4000) {
                            CsDiag.log("launch \(id) -> " + (String(data: r, encoding: .utf8) ?? "?"))
                            return
                        }
                        CsDiag.log("launch \(id): agent did not answer (\(attempt))")
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                    }
                }
            }
        }
    }

    func findJob(hostKey: String) async -> Bool {
        guard let url = URL(string: csServerBase + "/host/find-job") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        req.setValue(hostKey, forHTTPHeaderField: "x-host-key")
        guard let (body, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return false }
        return obj["find"] as? Bool ?? false
    }

    func reportFind(hostKey: String, ip: String) async {
        guard let url = URL(string: csServerBase + "/host/find-result"),
              let data = try? JSONSerialization.data(withJSONObject: ["ip": ip]) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(hostKey, forHTTPHeaderField: "x-host-key")
        req.httpBody = data
        _ = try? await URLSession.shared.data(for: req)
    }

    func reportRegistration(hostKey: String, ok: Bool, message: String) async {
        guard let url = URL(string: csServerBase + "/host/register-result"),
              let data = try? JSONSerialization.data(withJSONObject: ["ok": ok, "message": message]) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(hostKey, forHTTPHeaderField: "x-host-key")
        req.httpBody = data
        _ = try? await URLSession.shared.data(for: req)
    }

    func stop() {
        gameWatcher?.cancel()
        gameWatcher = nil
        host?.stop()
        host = nil
        running = false
        UIApplication.shared.isIdleTimerDisabled = false
        CsKeepAlive.stop()
        CsDiag.log("hosting stopped")
    }

    /// Sends the registered PS4's credentials to the server so remote players can be given them.
    func uploadConsole(hostKey: String, ps4Host: String) {
        guard let store = HostStore.current else {
            consoleStatus = csT("Console not shared: open this from the main screen")
            return
        }
        var picked = store.registeredHosts.first(where: { $0.serverMac.count == 6 })
        if let hid = store.discoveredHosts.first(where: { $0.hostAddr == ps4Host })?.hostId, hid.count == 12 {
            let chars = Array(hid)
            let mac = stride(from: 0, to: 12, by: 2).map { String(chars[$0...$0 + 1]) }.joined(separator: ":").uppercased()
            if let match = store.registeredHosts.first(where: { $0.serverMacString == mac }) {
                picked = match
            }
        }
        guard let reg = picked else {
            consoleStatus = csT("No registered console found. Register your PS4 in CloudStation-4 first.")
            return
        }
        let game = store.discoveredHosts.first(where: { $0.hostAddr == ps4Host })
        let body: [String: Any] = [
            "gameName": game?.runningAppName ?? "",
            "ps4State": ps4State,
            "titleId": game?.runningAppTitleId ?? "",
            "nickname": reg.serverNickname ?? "PS4",
            "mac": csHexString(reg.serverMac),
            "target": reg.target,
            "registKey": csHexString(reg.rpRegistKey),
            "rpKey": csHexString(reg.rpKey),
            "rpKeyType": reg.rpKeyType,
        ]
        let name = reg.serverNickname ?? "PS4"
        consoleStatus = csT("Sharing console…")
        Task {
            guard let url = URL(string: csServerBase + "/host/console"),
                  let data = try? JSONSerialization.data(withJSONObject: body) else {
                self.consoleStatus = csT("Could not share the console")
                return
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 60
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(hostKey, forHTTPHeaderField: "x-host-key")
            req.httpBody = data
            do {
                let (_, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                self.consoleStatus = code == 200 ? "Console shared: \(name)" : (code == 401 ? csT("Wrong host key. Scan the setup QR from the admin app again.") : "Could not share the console (\(code))")
            } catch {
                self.consoleStatus = csT("Could not share the console")
            }
        }
    }
}

struct HostModeView: View {
    @State private var showQrScanner = false
    @State private var qrPhoto: PhotosPickerItem?
    var autoCheck = false
    @Environment(\.dismiss) private var dismiss
    @State private var wizard: [String] = []
    @State private var wizardBusy = false
    @State private var agentBusy = false
    @State private var diagTest = ""
    @ObservedObject private var diag = CsDiag.shared
    @State private var agentMessage = ""
    @State private var scanMessage = ""
    @State private var scanBusy = false
    @State private var showResetConfirm = false
    @State private var ftpPort = UserDefaults.standard.string(forKey: "cs.ftpPort") ?? "2121"
    @ObservedObject private var model = HostModeModel.shared
    @State private var hostKey = CsKeychain.migrated("hostKey", legacy: "cs.hostKey")
    @State private var ps4Ip = UserDefaults.standard.string(forKey: "cs.ps4Ip") ?? ""
    @State private var showRegister = false
    @State private var showPsnLogin = false
    @State private var jobPin = ""
    @State private var jobAccount = ""
    @State private var showJobRegister = false
    @State private var psnMessage = ""
    @State private var unlocked = false
    @State private var pinText = ""
    @State private var pinError = ""
    @State private var tries = 0

    private func runWizard() async {
        guard !wizardBusy else { return }
        if hostKey.isEmpty { wizard = [csT("✗ No host key yet. Scan the setup QR from the admin app.")]; return }
        wizardBusy = true
        defer { wizardBusy = false }
        var lines: [String] = []
        wizard = [csT("… Checking the connection to CloudStation")]
        guard let cfg = await model.hostConfig(hostKey: hostKey) else {
            wizard = [csT("✗ Cannot reach CloudStation. Check this phone's internet and the host key.")]
            return
        }
        lines.append(csT("✓ Connected to CloudStation"))
        wizard = lines + [csT("… Searching for the PS4 on this network")]
        HostStore.current?.setDiscoveryActive(true)
        var found = ""
        for _ in 0..<10 {
            if let a = HostStore.current?.discoveredHosts.compactMap({ $0.hostAddr }).first, !a.isEmpty { found = a; break }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        if found.isEmpty { found = await CsAgentSender.scanSubnet() ?? "" }
        if found.isEmpty {
            wizard = lines + [csT("✗ No PS4 found. Turn it on (or rest mode) on the same network as this phone.")]
            return
        }
        ps4Ip = found
        UserDefaults.standard.set(found, forKey: "cs.ps4Ip")
        await model.reportFind(hostKey: hostKey, ip: found)
        lines.append(csT("✓ PS4 found at ") + found)
        if cfg.registered {
            lines.append(csT("✓ PS4 registered"))
            lines.append(csT("All set. Press Start hosting."))
        } else {
            lines.append(csT("✗ PS4 not registered yet. In the admin app: Hosts > Register PS4, then type the PIN."))
        }
        wizard = lines
    }

    private func submitPin() {
        if Date().timeIntervalSince1970 < UserDefaults.standard.double(forKey: "cs.lockUntil") {
            pinError = csT("Locked. Try again in a few minutes.")
            return
        }
        if !CsKeychain.hasPin {
            guard pinText.count >= 4 else { pinError = csT("Use at least 4 digits"); return }
            CsKeychain.setPin(pinText)
            unlocked = true
        } else if CsKeychain.checkPin(pinText) {
            tries = 0
            unlocked = true
        } else {
            tries += 1
            pinError = csT("Wrong code")
            if tries >= 5 {
                tries = 0
                UserDefaults.standard.set(Date().timeIntervalSince1970 + 300, forKey: "cs.lockUntil")
                dismiss()
            }
        }
        pinText = ""
    }

    private var lockView: some View {
        NavigationStack {
            Form {
                Section(footer: Text(CsKeychain.hasPin ? csT("Enter the lock code to open Host mode.") : csT("Set a lock code (4 digits or more). You will need it every time you open Host mode."))) {
                    SecureField(CsKeychain.hasPin ? csT("Lock code") : csT("New lock code"), text: $pinText)
                        .keyboardType(.numberPad)
                    Button("OK") { submitPin() }
                }
                if !pinError.isEmpty {
                    Text(pinError).foregroundColor(.red)
                }
                if CsKeychain.hasPin {
                    Section(footer: Text(csT("This deletes the lock code and the saved host key. Link the host again with the setup QR from the admin app."))) {
                        Button(csT("Forgot the code? Reset Host mode"), role: .destructive) { showResetConfirm = true }
                    }
                }
            }
            .navigationTitle(csT("Host mode"))
            .alert(csT("Reset Host mode?"), isPresented: $showResetConfirm) {
                Button(csT("Reset"), role: .destructive) {
                    CsKeychain.resetHostMode()
                    hostKey = ""
                    pinError = ""
                    pinText = ""
                }
                Button(csT("Cancel"), role: .cancel) {}
            } message: {
                Text(csT("The lock code and the host key are deleted. You will set a new code and scan the setup QR again."))
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(csT("Close")) { dismiss() }
                }
            }
        }
    }

    var body: some View {
        if unlocked { content } else { lockView }
    }

    private var content: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(model.running ? Color.green : Color.gray)
                            .frame(width: 12, height: 12)
                        Text(model.status.isEmpty ? (model.running ? csT("Hosting") : csT("Not hosting")) : model.status)
                            .font(.headline)
                    }
                    if !model.consoleStatus.isEmpty {
                        Text(model.consoleStatus)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    Button {
                        if model.running {
                            model.stop()
                        } else {
                            CsKeychain.set("hostKey", hostKey)
                            UserDefaults.standard.set(ps4Ip, forKey: "cs.ps4Ip")
                            model.start(hostKey: hostKey, ps4Host: ps4Ip)
                        }
                    } label: {
                        Text(model.running ? csT("Stop hosting") : csT("Start hosting"))
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(model.running ? .red : Color(red: 0.24, green: 0.65, blue: 1.0))
                    .disabled(!model.running && (hostKey.isEmpty || ps4Ip.isEmpty))
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                } header: {
                    Text(csT("Status"))
                } footer: {
                    Text(csT("Keep this screen open and the phone plugged in while hosting."))
                }
                Section(header: Text(csT("Setup"))) {
                    SecureField(csT("Host key"), text: $hostKey)
                        .textInputAutocapitalization(.never)
                    TextField(csT("PS4 IP address"), text: $ps4Ip)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                    TextField(csT("FTP port (2121)"), text: $ftpPort)
                        .keyboardType(.numberPad)
                    Button(csT("Scan setup QR")) { showQrScanner = true }
                    PhotosPicker(selection: $qrPhoto, matching: .images) { Text(csT("Scan QR from a photo")) }
                    Button(wizardBusy ? csT("Checking…") : csT("Check setup")) { Task { await runWizard() } }
                        .disabled(wizardBusy)
                    ForEach(wizard, id: \.self) { Text($0).font(.subheadline) }
                }
                Section(header: Text(csT("Diagnostics"))) {
                    Button(csT("Test PS4 ports")) {
                        Task { diagTest = await CsDiag.testPorts(ip: ps4Ip) }
                    }
                    .disabled(ps4Ip.isEmpty)
                    if !diagTest.isEmpty {
                        Text(diagTest).font(.system(.footnote, design: .monospaced))
                    }
                    Text(diag.text).font(.system(.caption2, design: .monospaced))
                    Button(csT("Copy log")) { UIPasteboard.general.string = diag.text }
                }
                Section(footer: Text(psnMessage.isEmpty ? csT("Only the PIN from the PS4 is needed, once. The address and Account ID are remembered.") : psnMessage)) {
                    Button(csT("Register PS4 (PIN only)")) { showRegister = true }
                        .disabled(ps4Ip.isEmpty)
                    Button(csT("Link PSN account (games list)")) {
                        let saved = SecureStore.shared.npsso
                        if saved.isEmpty {
                            showPsnLogin = true
                        } else {
                            psnMessage = csT("Linking…")
                            Task {
                                let r = await model.linkPsn(hostKey: hostKey, npsso: saved)
                                psnMessage = r
                                if r.contains("expired") { showPsnLogin = true }
                            }
                        }
                    }
                    .disabled(hostKey.isEmpty)
                    Button(scanBusy ? csT("Reading games…") : csT("Scan games from PS4")) {
                        scanBusy = true
                        UserDefaults.standard.set(ftpPort, forKey: "cs.ftpPort")
                        scanMessage = ""
                        Task {
                            scanMessage = await model.runScan(hostKey: hostKey, ip: ps4Ip, port: Int(ftpPort) ?? 2121)
                            scanBusy = false
                        }
                    }
                    .disabled(scanBusy || hostKey.isEmpty || ps4Ip.isEmpty)
                    Button(agentBusy ? csT("Sending…") : csT("Install agent on PS4")) {
                        agentBusy = true
                        agentMessage = ""
                        Task {
                            agentMessage = await CsAgentSender.install(ip: ps4Ip)
                            agentBusy = false
                        }
                    }
                    .disabled(agentBusy || ps4Ip.isEmpty)
                    if !agentMessage.isEmpty {
                        Text(agentMessage).font(.footnote).foregroundColor(.secondary)
                    }
                    if !scanMessage.isEmpty {
                        Text(scanMessage).font(.footnote).foregroundColor(.secondary)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(red: 0.027, green: 0.043, blue: 0.078).ignoresSafeArea())
            .preferredColorScheme(.dark)
            .onChange(of: qrPhoto) { item in
                guard let item = item else { return }
                Task {
                    var text = ""
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let ci = CIImage(data: data),
                       let det = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]),
                       let f = det.features(in: ci).first as? CIQRCodeFeature {
                        text = f.messageString ?? ""
                    }
                    let key = URLComponents(string: text)?.queryItems?.first(where: { $0.name == "key" })?.value?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    qrPhoto = nil
                    if !key.isEmpty {
                        hostKey = key
                        CsKeychain.set("hostKey", key)
                        await runWizard()
                    } else {
                        wizard = [csT(text.isEmpty ? "No QR code found in the photo" : "This is not a CloudStation setup QR")]
                    }
                }
            }
            .sheet(isPresented: $showQrScanner) {
                CsQrScannerView { text in
                    showQrScanner = false
                    let key = URLComponents(string: text)?.queryItems?.first(where: { $0.name == "key" })?.value?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !key.isEmpty {
                        hostKey = key
                        CsKeychain.set("hostKey", key)
                        Task { await runWizard() }
                    } else {
                        wizard = [csT("This is not a CloudStation setup QR")]
                    }
                }
            }
            .navigationTitle(csT("Host mode"))
            .task {
                // The admin app can send a PIN: pick it up and register the PS4 here.
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    guard unlocked, !showJobRegister, !hostKey.isEmpty else { continue }
                    if let job = await model.registerJob(hostKey: hostKey) {
                        if ps4Ip.isEmpty {
                            await model.reportRegistration(hostKey: hostKey, ok: false, message: csT("The host phone does not know the PS4 address yet"))
                        } else {
                            jobPin = job.pin
                            jobAccount = job.account
                            showJobRegister = true
                        }
                    }
                    if !scanBusy, await model.scanJob(hostKey: hostKey) {
                        scanBusy = true
                        scanMessage = await model.runScan(hostKey: hostKey, ip: ps4Ip, port: Int(ftpPort) ?? 2121)
                        scanBusy = false
                    }
                    if await model.findJob(hostKey: hostKey) {
                        HostStore.current?.setDiscoveryActive(true)
                        var found = ""
                        for _ in 0..<8 {
                            try? await Task.sleep(nanoseconds: 1_000_000_000)
                            if let a = HostStore.current?.discoveredHosts.first?.hostAddr, !a.isEmpty { found = a; break }
                        }
                        if found.isEmpty { found = await CsAgentSender.scanSubnet() ?? "" }
                        if !found.isEmpty { ps4Ip = found }
                        await model.reportFind(hostKey: hostKey, ip: found)
                    }
                }
            }
            .sheet(isPresented: $showJobRegister) {
                if let store = HostStore.current {
                    NavigationStack {
                        RegistrationView(hostStore: store, presetHost: ps4Ip,
                                         onRegistered: {
                            if !model.running && !hostKey.isEmpty && !ps4Ip.isEmpty {
                                CsKeychain.set("hostKey", hostKey)
                                UserDefaults.standard.set(ps4Ip, forKey: "cs.ps4Ip")
                                model.start(hostKey: hostKey, ps4Host: ps4Ip)
                            }
                        },
                                         autoPin: jobPin, autoAccount: jobAccount,
                                         onFinished: { ok, msg in
                            let key = hostKey
                            Task { await model.reportRegistration(hostKey: key, ok: ok, message: msg) }
                        })
                    }
                }
            }
            .sheet(isPresented: $showPsnLogin) {
                if let url = PyluxLoginService.shared.buildOAuthURL() {
                    LoginWebViewContainer(url: url) { npsso in
                        showPsnLogin = false
                        psnMessage = csT("Linking…")
                        Task { psnMessage = await model.linkPsn(hostKey: hostKey, npsso: npsso) }
                    }
                }
            }
            .sheet(isPresented: $showRegister) {
                if let store = HostStore.current {
                    NavigationStack {
                        RegistrationView(hostStore: store, presetHost: ps4Ip) {
                            // The PS4 is registered: start hosting by itself.
                            if !model.running && !hostKey.isEmpty && !ps4Ip.isEmpty {
                                CsKeychain.set("hostKey", hostKey)
                                UserDefaults.standard.set(ps4Ip, forKey: "cs.ps4Ip")
                                model.start(hostKey: hostKey, ps4Host: ps4Ip)
                            }
                        }
                    }
                }
            }
            .task {
                if autoCheck { await runWizard() }
            }
            .task {
                guard ps4Ip.isEmpty else { return }
                if !hostKey.isEmpty {
                    let saved = await model.savedPs4Ip(hostKey: hostKey)
                    if !saved.isEmpty { ps4Ip = saved; return }
                }
                HostStore.current?.setDiscoveryActive(true)
                while ps4Ip.isEmpty && !Task.isCancelled {
                    if let address = HostStore.current?.discoveredHosts.compactMap({ $0.hostAddr }).first {
                        ps4Ip = address
                        break
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(csT("Close")) { dismiss() }
                }
            }
        }
    }
}


// MARK: - Games (the owner's PS4 library)

struct CsGame: Identifiable {
    let titleId: String
    let name: String
    let image: String
    var art: String = ""
    let lastPlayed: String
    var id: String { titleId }
    /// Full-screen background of the game; falls back to the cover when the console had no artwork.
    var backdrop: URL? { art.isEmpty ? cover : URL(string: art) }
    var cusa: String { titleId.components(separatedBy: "_").first ?? titleId }
    var cover: URL? {
        if image.hasPrefix("http") { return URL(string: image) }
        let full = titleId.contains("_") ? titleId : titleId + "_00"
        return URL(string: "https://store.playstation.com/store/api/chihiro/00_09_000/titlecontainer/US/en/999/\(full)/image")
    }
}

struct CsGamesInfo {
    var games: [CsGame] = []
    var runningName = ""
    var runningId = ""
    var ps4 = "unknown"
}

extension CloudStationGate {
    func fetchGames() async -> CsGamesInfo? {
        guard let (code, obj) = await request("/api/games", method: "GET"), code == 200 else { return nil }
        var info = CsGamesInfo()
        for g in (obj["games"] as? [[String: Any]]) ?? [] {
            info.games.append(CsGame(
                titleId: g["titleId"] as? String ?? "",
                name: g["name"] as? String ?? "",
                image: g["image"] as? String ?? "",
                art: g["art"] as? String ?? "",
                lastPlayed: g["lastPlayed"] as? String ?? ""))
        }
        if let r = obj["running"] as? [String: Any] {
            info.runningName = r["name"] as? String ?? ""
            info.runningId = r["titleId"] as? String ?? ""
        }
        info.ps4 = obj["ps4"] as? String ?? "unknown"
        return info
    }
}

extension View {
    /// Liquid Glass on iOS 26 and later, frosted blur on older iPhones.
    @ViewBuilder
    func csGlass<S: Shape>(_ shape: S) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
                .overlay(shape.stroke(Color.white.opacity(0.18), lineWidth: 1))
        }
        #else
        self.background(.ultraThinMaterial, in: shape)
            .overlay(shape.stroke(Color.white.opacity(0.18), lineWidth: 1))
        #endif
    }
}

/// Two game controllers side by side.
struct CsGamepadsIcon: View {
    var color: Color = .white
    var size: CGFloat = 16
    var body: some View {
        ZStack {
            Image(systemName: "gamecontroller.fill")
                .font(.system(size: size * 0.9))
                .opacity(0.55)
                .offset(x: -size * 0.32, y: -size * 0.22)
            Image(systemName: "gamecontroller.fill")
                .font(.system(size: size * 0.9))
                .offset(x: size * 0.32, y: size * 0.22)
        }
        .foregroundColor(color)
        .frame(width: size * 1.8, height: size * 1.5)
    }
}

struct GamesView: View {
    @EnvironmentObject private var gate: CloudStationGate
    @State private var info = CsGamesInfo()
    @State private var loaded = false
    @State private var picked: CsGame?
    @State private var search = ""
    @State private var message = ""
    @Environment(\.verticalSizeClass) private var vSize
    private var compact: Bool { vSize == .compact }
    private var rtl: LayoutDirection { csArabic ? .rightToLeft : .leftToRight }

    private var shown: [CsGame] {
        let q = search.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? info.games : info.games.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.titleId.localizedCaseInsensitiveContains(q) }
    }

    private func isRunning(_ g: CsGame) -> Bool {
        !info.runningId.isEmpty && (info.runningId.components(separatedBy: "_").first ?? "") == g.cusa
    }

    var body: some View {
        ZStack {
            if info.games.isEmpty {
                Text(loaded
                     ? (info.ps4 == "offline" ? csT("The PS4 host is offline right now") : csT("No games yet.\nThe owner has to link a PSN account on the host phone."))
                     : csT("Loading…"))
                    .foregroundColor(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .padding(30)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 12) {
                        searchField
                        if !message.isEmpty {
                            Text(message).font(.footnote).foregroundColor(.white.opacity(0.85))
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 14)], spacing: 16) {
                            ForEach(shown) { g in tile(g) }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 80)
                }
                .refreshable { await load() }
            }
            if let g = picked { popup(g) }
        }
        .background(CsGamesBackdrop(art: info.games.first(where: { isRunning($0) })?.backdrop))
        .environment(\.layoutDirection, rtl)
        .task { await load() }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundColor(.white.opacity(0.6))
            TextField(csT("Search games"), text: $search)
                .foregroundColor(.white)
                .autocorrectionDisabled()
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(Color.white.opacity(0.1))
        .clipShape(Capsule())
    }

    private func tile(_ g: CsGame) -> some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            message = ""
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { picked = g }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                CsGameImage(url: g.cover, title: g.name.isEmpty ? g.titleId : g.name)
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(isRunning(g) ? Color.green : Color.white.opacity(0.12), lineWidth: isRunning(g) ? 3 : 1))
                Text(g.name.isEmpty ? g.titleId : g.name)
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
    }

    private func close() {
        withAnimation(.easeOut(duration: 0.2)) { picked = nil }
    }

    private func popup(_ g: CsGame) -> some View {
        ZStack {
            Color.black.opacity(0.65)
                .contentShape(Rectangle())
                .onTapGesture { close() }
            CsGameImage(url: g.backdrop)
                .frame(maxWidth: compact ? 440 : 380)
                .frame(height: compact ? 300 : 440)
                .overlay(alignment: .bottom) {
                    controls(g)
                        .csGlass(RoundedRectangle(cornerRadius: 22))
                        .padding(10)
                }
                .overlay(alignment: .topTrailing) {
                    Button { close() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 36, height: 36)
                            .csGlass(Circle())
                    }
                    .padding(10)
                }
                .clipShape(RoundedRectangle(cornerRadius: 30))
                .overlay(RoundedRectangle(cornerRadius: 30).stroke(Color.white.opacity(0.2), lineWidth: 1))
                .padding(.horizontal, 24)
        }
        .transition(.opacity)
    }

    private func controls(_ g: CsGame) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(g.name.isEmpty ? g.titleId : g.name)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        badge("PS4")
                        badge(g.cusa)
                    }
                }
                Spacer(minLength: 4)
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    Task { message = await gate.requestTwoPlayer() }
                    close()
                } label: {
                    Image(systemName: "person.2.fill")
                        .foregroundColor(.white)
                        .frame(width: 42, height: 42)
                        .background(Color.white.opacity(0.18), in: Circle())
                }
                .accessibilityLabel(csT("Two players"))
                Button { play(g) } label: {
                    Label(csT("Play"), systemImage: "play.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 18).frame(height: 42)
                        .background(Color.white, in: Capsule())
                }
                .disabled(gate.remoteActive)
                .opacity(gate.remoteActive ? 0.5 : 1)
            }
            if isRunning(g) || !info.runningName.isEmpty {
                Text(isRunning(g) ? csT("This game is open on the PS4 now. You will join it.")
                     : csT("Another game is open now:") + " \(info.runningName)")
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.8))
            }
        }
        .padding(14)
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Color(red: 0.0, green: 0.45, blue: 0.85).opacity(0.75))
            .clipShape(Capsule())
    }

    private func play(_ g: CsGame) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let alreadyOpen = isRunning(g)
        close()
        Task {
            await gate.startRemote()
            if !alreadyOpen && gate.remoteActive {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                message = await gate.requestLaunch(g.cusa)
            }
        }
    }

    private func load() async {
        if let i = await gate.fetchGames() { info = i }
        loaded = true
    }
}

/// Behind the games list: the open game's art, blurred; otherwise soft lights and the four pad symbols.
struct CsGamesBackdrop: View {
    var art: URL?

    private func symbol(_ name: String, _ color: Color, _ size: CGFloat, _ x: CGFloat, _ y: CGFloat) -> some View {
        Image(systemName: name)
            .font(.system(size: size, weight: .light))
            .foregroundColor(color.opacity(0.16))
            .offset(x: x, y: y)
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.03, green: 0.07, blue: 0.2), Color(red: 0.16, green: 0.08, blue: 0.3), Color(red: 0.02, green: 0.03, blue: 0.09)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            if let art = art {
                Color.clear
                    .overlay(CsGameImage(url: art).blur(radius: 24))
                    .clipped()
                Color.black.opacity(0.55)
            } else {
                Circle().fill(Color(red: 0.0, green: 0.55, blue: 0.95).opacity(0.28)).frame(width: 300).blur(radius: 90).offset(x: -130, y: -230)
                Circle().fill(Color(red: 0.75, green: 0.2, blue: 0.8).opacity(0.22)).frame(width: 320).blur(radius: 100).offset(x: 140, y: 240)
                symbol("triangle", .green, 120, -120, -170)
                symbol("circle", .red, 130, 130, -40)
                symbol("xmark", .blue, 110, -110, 160)
                symbol("square", .pink, 110, 110, 300)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Game artwork that fills whatever frame it is given.
struct CsGameImage: View {
    let url: URL?
    /// Shown while there is no picture.
    var title: String = ""

    var body: some View {
        Color.white.opacity(0.08)
            .overlay(
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .padding(10)
            )
            .overlay(
                CachedAsyncImage(url: url) { phase in
                    if case .success(let img) = phase { img.resizable().scaledToFill() }
                }
            )
            .clipped()
            .contentShape(Rectangle())
    }
}

/// The big card on the "Devices" tab: the shared PS4, its state and the last game played on it.
struct CsHeroCard: View {
    @EnvironmentObject private var gate: CloudStationGate
    @State private var info = CsGamesInfo()
    @Environment(\.verticalSizeClass) private var vSize
    private var compact: Bool { vSize == .compact }

    /// Only the game that is really open on the console; no picture is made up when there is none.
    private var game: CsGame? {
        guard !info.runningId.isEmpty else { return nil }
        let run = info.runningId.components(separatedBy: "_").first ?? ""
        return info.games.first(where: { $0.cusa == run })
            ?? CsGame(titleId: info.runningId, name: info.runningName, image: "", lastPlayed: "")
    }

    private var state: (String, Color) {
        switch gate.hostState {
        case "available": return (csT("PS4 is on"), .green)
        case "busy": return (csT("PS4 is busy"), .orange)
        case "": return (csT("PS4 status unknown"), .gray)
        default: return (csT("PS4 not reachable"), .gray)
        }
    }

    private var buttonTitle: String {
        if gate.hostState == "busy" { return gate.queuePosition > 0 ? csT("Leave the queue") : csT("Join the queue") }
        return csT("Enter")
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            CsGameImage(url: game?.backdrop)
            LinearGradient(colors: [Color.black.opacity(0.45), .clear, Color.black.opacity(0.75)], startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 0) {
                Text(game.map { $0.name.isEmpty ? $0.titleId : $0.name } ?? "CloudStation-4")
                    .font(.system(size: compact ? 20 : 26, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                if game == nil && !gate.hostState.isEmpty {
                    Text(csT("No game is open now"))
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.75))
                }
                Spacer(minLength: 0)
                HStack(spacing: 10) {
                    Image(systemName: "gamecontroller.fill").foregroundColor(.white)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("PS4").font(.subheadline.weight(.bold)).foregroundColor(.white)
                        HStack(spacing: 5) {
                            Circle().fill(state.1).frame(width: 7, height: 7)
                            Text(gate.queuePosition > 0 ? state.0 + "  •  دورك رقم \(gate.queuePosition)" : state.0)
                                .font(.caption2).foregroundColor(.white.opacity(0.85))
                        }
                    }
                    Spacer()
                    if gate.hostState == "available" || gate.hostState == "busy" {
                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            Task {
                                if gate.hostState == "available" { await gate.startRemote() }
                                else if gate.queuePosition > 0 { await gate.leaveQueue() }
                                else { await gate.joinQueue() }
                            }
                        } label: {
                            Label(buttonTitle, systemImage: gate.hostState == "busy" ? "clock" : "play.fill")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundColor(.black)
                                .padding(.horizontal, 18).frame(height: 40)
                                .background(Color.white)
                                .clipShape(Capsule())
                        }
                        .disabled(gate.remoteActive)
                        .opacity(gate.remoteActive ? 0.5 : 1)
                    }
                }
                .padding(10)
                .csGlass(RoundedRectangle(cornerRadius: 22))
            }
            .padding(14)
        }
        .frame(height: compact ? 150 : 300)
        .clipShape(RoundedRectangle(cornerRadius: 24))
        .overlay(RoundedRectangle(cornerRadius: 24).stroke(Color.white.opacity(0.15), lineWidth: 1))
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .environment(\.layoutDirection, csArabic ? .rightToLeft : .leftToRight)
        .task {
            while !Task.isCancelled {
                if let i = await gate.fetchGames() { info = i }
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
    }
}

struct GameDetailView: View {
    let game: CsGame
    let info: CsGamesInfo
    @EnvironmentObject private var gate: CloudStationGate
    @Environment(\.dismiss) private var dismiss
    private let blue = Color(red: 0.0, green: 0.62, blue: 0.89)

    private var note: String {
        let same = !info.runningId.isEmpty && (info.runningId.components(separatedBy: "_").first ?? "") == game.cusa
        if same { return csT("This game is open on the PS4 now. You will join it.") }
        if !info.runningName.isEmpty { return "Another game is open now: \(info.runningName). You will join it; pick this one from the PS4 home." }
        return csT("The PS4 home opens, then pick this game.")
    }

    var body: some View {
        ZStack {
            Color(red: 0.01, green: 0.035, blue: 0.09).ignoresSafeArea()
            VStack(spacing: 14) {
                AsyncImage(url: game.cover) { phase in
                    switch phase {
                    case .success(let img): img.resizable().scaledToFill()
                    default: Color.white.opacity(0.08).overlay(Image("PyluxLogo").resizable().scaledToFit().padding(50).opacity(0.5))
                    }
                }
                .frame(width: 260, height: 260)
                .clipShape(RoundedRectangle(cornerRadius: 24))
                .padding(.top, 30)
                Text(game.name)
                    .font(.title2.weight(.bold))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                Text(game.cusa).font(.subheadline).foregroundColor(blue)
                if game.lastPlayed.count >= 10 {
                    Text("Last played \(game.lastPlayed.prefix(10))").font(.footnote).foregroundColor(.gray)
                }
                Text(note)
                    .font(.footnote)
                    .foregroundColor(.white.opacity(0.7))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Button {
                    dismiss()
                    Task { await gate.startRemote() }
                } label: {
                    Label(csT("Play"), systemImage: "play.fill")
                        .font(.headline)
                        .foregroundColor(.white)
                        .frame(width: 220, height: 54)
                        .background(blue)
                        .cornerRadius(27)
                }
                .disabled(gate.remoteActive)
                Button(csT("Back")) { dismiss() }.foregroundColor(.gray)
                Spacer()
            }
            .padding(.horizontal, 20)
        }
    }
}


// MARK: - Top banner: is the PS4 there?

// MARK: - Games scan (reads the installed games from a jailbroken PS4 over FTP, port 2121)

struct CsScanGame {
    let titleId: String
    let name: String
    let icon: String
}

final class CsMiniFtp {
    private let host: String
    private let port: Int
    private var input: InputStream?
    private var output: OutputStream?
    private var pending = Data()

    init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    /// iOS has no Stream.getStreamsToHost, so the pair comes from Core Foundation.
    private func openPair(_ h: String, _ p: Int) -> (InputStream, OutputStream)? {
        var r: Unmanaged<CFReadStream>?
        var w: Unmanaged<CFWriteStream>?
        CFStreamCreatePairWithSocketToHost(nil, h as CFString, UInt32(p), &r, &w)
        guard let rs = r?.takeRetainedValue(), let ws = w?.takeRetainedValue() else { return nil }
        return (rs as InputStream, ws as OutputStream)
    }

    private func waitOpen(_ s: Stream, _ seconds: Double) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            switch s.streamStatus {
            case .open, .reading, .writing: return true
            case .error, .closed, .atEnd: return false
            default: Thread.sleep(forTimeInterval: 0.02)
            }
        }
        return false
    }

    /// Some bytes, an empty Data at the end of the stream, or nil on timeout.
    private func readSome(_ s: InputStream, _ seconds: Double) -> Data? {
        let end = Date().addingTimeInterval(seconds)
        var buf = [UInt8](repeating: 0, count: 16384)
        while Date() < end {
            if s.hasBytesAvailable {
                let n = s.read(&buf, maxLength: buf.count)
                if n > 0 { return Data(buf[0..<n]) }
                return Data()
            }
            if s.streamStatus == .atEnd || s.streamStatus == .closed || s.streamStatus == .error { return Data() }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return nil
    }

    private func readLine(_ seconds: Double = 15) -> String? {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let r = pending.firstIndex(of: 10) {
                let line = pending[pending.startIndex..<r]
                pending = Data(pending[(r + 1)...])
                return String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard let inp = input, let d = readSome(inp, 0.5) else { continue }
            if d.isEmpty { return nil }
            pending.append(d)
        }
        return nil
    }

    private func reply() -> (code: Int, text: String) {
        guard var line = readLine() else { return (0, "") }
        let code = Int(line.prefix(3)) ?? 0
        if line.count > 3, line[line.index(line.startIndex, offsetBy: 3)] == "-" {
            while let l = readLine() {
                line = l
                if l.hasPrefix("\(code) ") { break }
            }
        }
        return (code, line)
    }

    @discardableResult
    private func cmd(_ c: String) -> (code: Int, text: String) {
        let bytes = Array((c + "\r\n").utf8)
        _ = output?.write(bytes, maxLength: bytes.count)
        return reply()
    }

    func connect() -> Bool {
        guard let (ii, oo) = openPair(host, port) else { return false }
        input = ii
        output = oo
        ii.open()
        oo.open()
        guard waitOpen(ii, 6), waitOpen(oo, 6) else { close(); return false }
        _ = reply()
        let u = cmd("USER anonymous")
        if u.code == 331 { cmd("PASS cloudstation") }
        cmd("TYPE I")
        return true
    }

    private func pasv() -> (InputStream, OutputStream)? {
        let r = cmd("PASV")
        guard r.code == 227,
              let open = r.text.firstIndex(of: "("), let close = r.text.firstIndex(of: ")") else { return nil }
        let parts = r.text[r.text.index(after: open)..<close].split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 6 else { return nil }
        guard let (ii, oo) = openPair(host, parts[4] * 256 + parts[5]) else { return nil }
        ii.open()
        oo.open()
        guard waitOpen(ii, 6) else { ii.close(); oo.close(); return nil }
        return (ii, oo)
    }

    private func readAll(_ s: InputStream, max: Int, seconds: Double) -> Data? {
        var out = Data()
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            guard let d = readSome(s, 1) else { continue }
            if d.isEmpty { return out }
            out.append(d)
            if out.count > max { return nil }
        }
        return nil
    }

    func list(_ path: String) -> [String] {
        guard let (di, d_o) = pasv() else { return [] }
        let r = cmd("LIST \(path)")
        if r.code >= 400 || r.code == 0 { di.close(); d_o.close(); return [] }
        let data = readAll(di, max: 2_000_000, seconds: 20) ?? Data()
        di.close()
        d_o.close()
        if r.code == 150 || r.code == 125 { _ = reply() }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    func get(_ path: String, max: Int) -> Data? {
        guard let (di, d_o) = pasv() else { return nil }
        let r = cmd("RETR \(path)")
        if r.code >= 400 || r.code == 0 { di.close(); d_o.close(); return nil }
        let data = readAll(di, max: max, seconds: 20)
        di.close()
        d_o.close()
        if r.code == 150 || r.code == 125 { _ = reply() }
        return data
    }

    func close() {
        if input != nil { cmd("QUIT") }
        input?.close()
        output?.close()
        input = nil
        output = nil
    }
}

private func csParseSfo(_ b: Data) -> [String: String] {
    let bytes = [UInt8](b)
    var result: [String: String] = [:]
    func u16(_ o: Int) -> Int { o + 2 <= bytes.count ? Int(bytes[o]) | Int(bytes[o + 1]) << 8 : 0 }
    func u32(_ o: Int) -> Int { o + 4 <= bytes.count ? Int(bytes[o]) | Int(bytes[o + 1]) << 8 | Int(bytes[o + 2]) << 16 | Int(bytes[o + 3]) << 24 : 0 }
    guard bytes.count >= 20, u32(0) == 0x46535000 else { return result }
    let keyOff = u32(8), dataOff = u32(12), n = u32(16)
    for i in 0..<min(n, 200) {
        let e = 20 + i * 16
        if e + 16 > bytes.count { break }
        let ks = keyOff + u16(e), fmt = u16(e + 2), len = u32(e + 4), dOff = u32(e + 12)
        guard ks < bytes.count else { continue }
        var ke = ks
        while ke < bytes.count && bytes[ke] != 0 { ke += 1 }
        let key = String(decoding: bytes[ks..<ke], as: UTF8.self)
        if fmt == 0x0204 || fmt == 0x0004 {
            let st = dataOff + dOff
            if st >= 0 && len >= 0 && st + len <= bytes.count {
                var en = st
                while en < st + len && bytes[en] != 0 { en += 1 }
                result[key] = String(decoding: bytes[st..<en], as: UTF8.self)
            }
        }
    }
    return result
}

private func csSmallIcon(_ png: Data) -> String {
    guard let img = UIImage(data: png) else { return "" }
    let size = CGSize(width: 256, height: 256)
    let fmt = UIGraphicsImageRendererFormat()
    fmt.scale = 1
    let jpg = UIGraphicsImageRenderer(size: size, format: fmt).jpegData(withCompressionQuality: 0.75) { _ in
        img.draw(in: CGRect(origin: .zero, size: size))
    }
    return jpg.base64EncodedString()
}

/// Blocking: call from a background task. Returns the games found and an error text (empty when it worked).
func csScanGames(host: String, port: Int = 2121) -> (games: [CsScanGame], error: String) {
    let ftp = CsMiniFtp(host: host, port: port)
    guard ftp.connect() else {
        return ([], "Cannot connect to the PS4 FTP (port \(port)). Start the FTP server on the PS4 first.")
    }
    defer { ftp.close() }
    let isId: (String) -> Bool = { s in
        s.count == 9 && s.hasPrefix("CUSA") && s.dropFirst(4).allSatisfy { $0.isNumber }
    }
    var games: [CsScanGame] = []
    for root in ["/user/appmeta", "/system_data/priv/appmeta", "/user/app"] {
        let ids = Array(Set(ftp.list(root).compactMap { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).last.map(String.init) }.filter(isId))).sorted()
        if ids.isEmpty { continue }
        for id in ids.prefix(100) {
            var props: [String: String] = [:]
            var icon = ""
            for dir in ["\(root)/\(id)", "\(root)/\(id)/sce_sys"] {
                if props.isEmpty, let b = ftp.get("\(dir)/param.sfo", max: 200_000) { props = csParseSfo(b) }
                if icon.isEmpty, let b = ftp.get("\(dir)/icon0.png", max: 3_000_000) { icon = csSmallIcon(b) }
                if !props.isEmpty && !icon.isEmpty { break }
            }
            let cat = props["CATEGORY"] ?? ""
            if !cat.isEmpty && !cat.hasPrefix("gd") { continue }
            games.append(CsScanGame(titleId: id, name: props["TITLE"] ?? id, icon: icon))
        }
        if !games.isEmpty { break }
    }
    return games.isEmpty ? ([], csT("No games found in the PS4 folders")) : (games, "")
}

extension HostModeModel {
    func scanJob(hostKey: String) async -> Bool {
        guard let url = URL(string: csServerBase + "/host/scan-job") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        req.setValue(hostKey, forHTTPHeaderField: "x-host-key")
        guard let (body, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return false }
        return obj["scan"] as? Bool ?? false
    }

    private func postScan(hostKey: String, games: [[String: String]], error: String, total: Int) async {
        guard let url = URL(string: csServerBase + "/host/scan-result"),
              let data = try? JSONSerialization.data(withJSONObject: ["games": games, "error": error, "total": total] as [String: Any]) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(hostKey, forHTTPHeaderField: "x-host-key")
        req.httpBody = data
        _ = try? await URLSession.shared.data(for: req)
    }

    /// Reads the games from the PS4 (through the agent app when it runs, else FTP), sends them to CloudStation
    /// and returns a short message for the screen.
    func runScan(hostKey: String, ip: String, port: Int = 2121) async -> String {
        if ip.isEmpty {
            let e = csT("The host phone does not know the PS4 address yet")
            await postScan(hostKey: hostKey, games: [], error: e, total: 0)
            return e
        }
        // 1) the CloudStation agent on the PS4: real titles, icons and artwork, no FTP needed
        if let list = await csAgentGameList(ip: ip), !list.isEmpty {
            var sent = 0
            var batch: [[String: String]] = []
            for item in list {
                var row: [String: String] = ["titleId": item.id, "name": item.name]
                if let d = await csAgentFetch(ip: ip, path: "/icon/\(item.id)", max: 4_000_000) {
                    row["icon"] = csJpegBase64(d, side: 256, quality: 0.75)
                }
                if item.art, let d = await csAgentFetch(ip: ip, path: "/art/\(item.id)", max: 12_000_000) {
                    row["art"] = csJpegBase64(d, width: 800, height: 450, quality: 0.6)
                }
                batch.append(row)
                if batch.count >= 6 {
                    await postScan(hostKey: hostKey, games: batch, error: "", total: sent + batch.count)
                    sent += batch.count
                    batch = []
                }
            }
            if !batch.isEmpty {
                await postScan(hostKey: hostKey, games: batch, error: "", total: sent + batch.count)
                sent += batch.count
            }
            return "\(sent) " + csT("games sent to CloudStation")
        }
        // 2) fallback: FTP
        let r = await Task.detached(priority: .utility) { csScanGames(host: ip, port: port) }.value
        let rows: [[String: String]] = r.games.map { ["titleId": $0.titleId, "name": $0.name, "icon": $0.icon] }
        await postScan(hostKey: hostKey, games: rows, error: r.error, total: rows.count)
        return r.error.isEmpty ? "\(r.games.count) " + csT("games sent to CloudStation") : r.error
    }
}

struct CsAgentGame { let id: String; let name: String; let art: Bool }

/// Games with an icon that the agent app on the PS4 reports (nil when the agent does not answer).
func csAgentGameList(ip: String) async -> [CsAgentGame]? {
    guard let d = await csAgentFetch(ip: ip, path: "/games", max: 2_000_000),
          let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          let arr = obj["games"] as? [[String: Any]] else { return nil }
    return arr.compactMap { g in
        guard let id = g["titleId"] as? String, (g["icon"] as? Bool) == true else { return nil }
        if id.hasPrefix("CSTN") { return nil }
        return CsAgentGame(id: id, name: (g["name"] as? String) ?? id, art: (g["art"] as? Bool) ?? false)
    }
}

func csAgentFetch(ip: String, path: String, max: Int) async -> Data? {
    guard let url = URL(string: "http://\(ip):8765\(path)") else { return nil }
    var req = URLRequest(url: url)
    req.timeoutInterval = 20
    guard let (d, resp) = try? await URLSession.shared.data(for: req),
          (resp as? HTTPURLResponse)?.statusCode == 200, d.count <= max else { return nil }
    return d
}

func csJpegBase64(_ data: Data, side: CGFloat, quality: CGFloat) -> String {
    csJpegBase64(data, width: side, height: side, quality: quality)
}

func csJpegBase64(_ data: Data, width: CGFloat, height: CGFloat, quality: CGFloat) -> String {
    guard let img = UIImage(data: data) else { return "" }
    let fmt = UIGraphicsImageRendererFormat()
    fmt.scale = 1
    let size = CGSize(width: width, height: height)
    let jpg = UIGraphicsImageRenderer(size: size, format: fmt).jpegData(withCompressionQuality: quality) { _ in
        img.draw(in: CGRect(origin: .zero, size: size))
    }
    return jpg.base64EncodedString()
}

// MARK: - Accounts on this phone (PS5-style profile picker)

struct CsProfile: Codable, Identifiable, Equatable {
    var name: String
    var token: String
    var id: String { token }
}

enum CsProfiles {
    static func load() -> [CsProfile] {
        guard let s = CsKeychain.get("profiles"), let d = s.data(using: .utf8),
              let a = try? JSONDecoder().decode([CsProfile].self, from: d) else { return [] }
        return a
    }
    private static func save(_ a: [CsProfile]) {
        if let d = try? JSONEncoder().encode(a), let s = String(data: d, encoding: .utf8) { CsKeychain.set("profiles", s) }
    }
    static func upsert(_ p: CsProfile) {
        var a = load().filter { $0.token != p.token }
        a.append(p)
        save(a)
    }
    static func remove(token: String) { save(load().filter { $0.token != token }) }
}

struct ProfilePickerView: View {
    @EnvironmentObject private var gate: CloudStationGate
    @State private var profiles = CsProfiles.load()
    @State private var adding = false
    @AppStorage("cs.lang") private var csLang = "ar"
    private let blue = Color(red: 0.0, green: 0.62, blue: 0.89)

    private func color(_ name: String) -> [Color] {
        let palette: [[Color]] = [
            [Color(red: 0.0, green: 0.62, blue: 0.89), Color(red: 0.0, green: 0.3, blue: 0.7)],
            [Color(red: 0.95, green: 0.45, blue: 0.2), Color(red: 0.75, green: 0.15, blue: 0.2)],
            [Color(red: 0.4, green: 0.8, blue: 0.4), Color(red: 0.1, green: 0.5, blue: 0.35)],
            [Color(red: 0.7, green: 0.45, blue: 0.95), Color(red: 0.35, green: 0.2, blue: 0.7)],
            [Color(red: 0.95, green: 0.75, blue: 0.2), Color(red: 0.8, green: 0.45, blue: 0.1)],
        ]
        let h = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palette[h % palette.count]
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.03, green: 0.06, blue: 0.16), Color(red: 0.0, green: 0.0, blue: 0.03)],
                           startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            VStack(spacing: 28) {
                Spacer()
                Image("PyluxLogo").resizable().aspectRatio(contentMode: .fit).frame(height: 70)
                Text(csT("Who's playing?"))
                    .font(.system(size: 28, weight: .bold))
                    .foregroundColor(.white)
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 22)], spacing: 26) {
                        ForEach(profiles) { p in
                            Button {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                Task { await gate.select(p) }
                            } label: {
                                VStack(spacing: 10) {
                                    ZStack {
                                        Circle().fill(LinearGradient(colors: color(p.name), startPoint: .topLeading, endPoint: .bottomTrailing))
                                        Text(String(p.name.prefix(1)).uppercased())
                                            .font(.system(size: 42, weight: .bold)).foregroundColor(.white)
                                    }
                                    .frame(width: 96, height: 96)
                                    .shadow(color: .black.opacity(0.5), radius: 8)
                                    Text(p.name).font(.subheadline.weight(.semibold)).foregroundColor(.white).lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) {
                                    CsProfiles.remove(token: p.token)
                                    profiles = CsProfiles.load()
                                } label: { Label(csT("Remove from this phone"), systemImage: "trash") }
                            }
                        }
                        Button { adding = true } label: {
                            VStack(spacing: 10) {
                                ZStack {
                                    Circle().fill(Color.white.opacity(0.08))
                                    Circle().stroke(Color.white.opacity(0.35), style: StrokeStyle(lineWidth: 2, dash: [6, 5]))
                                    Image(systemName: "plus").font(.system(size: 34, weight: .semibold)).foregroundColor(.white.opacity(0.85))
                                }
                                .frame(width: 96, height: 96)
                                Text(csT("Add account")).font(.subheadline.weight(.semibold)).foregroundColor(.white.opacity(0.8))
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 30)
                }
                .frame(maxHeight: 340)
                Spacer()
                HStack(spacing: 24) {
                    Button(csLang == "ar" ? "English" : "العربية") { csLang = (csLang == "ar") ? "en" : "ar" }
                }
                .font(.footnote).foregroundColor(blue)
                Text("© 2026 Krg").font(.caption2).foregroundColor(.gray).padding(.bottom, 10)
            }
        }
        .environment(\.layoutDirection, csLang == "ar" ? .rightToLeft : .leftToRight)
        .preferredColorScheme(.dark)
        .onAppear { profiles = CsProfiles.load() }
        .sheet(isPresented: $adding) { CodeGateView().environmentObject(gate) }
    }
}

// MARK: - Language (Arabic is the default for CloudStation screens; "EN" in the login screen switches)

private let csAr: [String: String] = [
    "Your play time is over": "انتهى وقت اللعب المتاح لك",
    "5 minutes left": "بقيت 5 دقائق",
    "Unlimited": "غير محدود",
    "Time left": "الوقت المتبقي",
    "time is over": "انتهى الوقت",
    "OK": "حسناً",
    "Diagnostics": "الفحص",
    "Test PS4 ports": "فحص منافذ الـPS4",
    "Copy log": "نسخ السجل",
    "Install agent on PS4": "تثبيت الوكيل على PS4",
    "Sending…": "جارٍ الإرسال…",
    "Could not download the agent files. Check the internet.": "تعذر تنزيل ملفات الوكيل. تحقق من الإنترنت.",
    "The agent is already running on the PS4.": "الوكيل يعمل أصلاً على الـPS4.",
    "Port 9090 refused. Make sure GoldHEN is loaded on the PS4 (it is after the jailbreak).": "المنفذ 9090 رفض الاتصال. تأكد أن GoldHEN محمّل على الـPS4 (بعد الجيلبريك).",
    "The loader did not answer on port 9021. Try again once.": "المحمّل لم يرد على المنفذ 9021. جرّب مرة أخرى.",
    "Agent is running on the PS4.": "الوكيل يعمل على الـPS4.",
    "Sent, but the agent does not answer yet. Try again in a few seconds.": "أُرسل، لكن الوكيل لا يرد بعد. جرّب بعد ثوانٍ.",
    "No connection": "لا يوجد اتصال",
    "Looking for a free host…": "نبحث عن هوست متاح…",
    "No host available right now": "لا يوجد هوست متاح الآن",
    "The host has no console registered yet": "لم يتم تسجيل أي PS4 على الهوست بعد",
    "Could not open the local ports": "تعذّر فتح المنافذ المحلية",
    "Starting the game…": "جاري تشغيل اللعبة…",
    "Connected, but the console could not be added to the list": "تم الاتصال لكن تعذّرت إضافة الجهاز للقائمة",
    "Your access was suspended": "تم إيقاف دخولك",
    "Access removed": "تمت إزالة الدخول",
    "Access Code": "كود الدخول",
    "Enter": "دخول",
    "Host mode": "وضع الهوست",
    "Stopped": "متوقف",
    "Connecting to server…": "جاري الاتصال بالسيرفر…",
    "Online, waiting for a player": "متصل، ننتظر لاعباً",
    "PlayStation": "بلايستيشن",
    "Starting…": "جاري البدء…",
    "Stop remote": "إيقاف",
    "Could not reach the server": "تعذّر الوصول للسيرفر",
    "Console not shared: open this from the main screen": "لم تتم مشاركة الجهاز: افتح هذا من الشاشة الرئيسية",
    "No registered console found. Register your PS4 in CloudStation-4 first.": "لا يوجد PS4 مسجّل. سجّل الـPS4 في CloudStation-4 أولاً.",
    "Sharing console…": "جاري مشاركة الجهاز…",
    "Could not share the console": "تعذّرت مشاركة الجهاز",
    "✗ No host key yet. Scan the setup QR from the admin app.": "✗ لا يوجد مفتاح هوست. امسح كود QR من تطبيق الأدمن.",
    "… Checking the connection to CloudStation": "… فحص الاتصال بـCloudStation",
    "✗ Cannot reach CloudStation. Check this phone's internet and the host key.": "✗ تعذّر الوصول لـCloudStation. تأكد من إنترنت هذا التلفون ومن مفتاح الهوست.",
    "✓ Connected to CloudStation": "✓ متصل بـCloudStation",
    "… Searching for the PS4 on this network": "… البحث عن الـPS4 على هذه الشبكة",
    "✗ No PS4 found. Turn it on (or rest mode) on the same network as this phone.": "✗ لم نجد PS4. شغّله (أو وضع الراحة) على نفس شبكة هذا التلفون.",
    "✓ PS4 registered": "✓ الـPS4 مسجّل",
    "All set. Press Start hosting.": "كل شيء جاهز. اضغط بدء الاستضافة.",
    "✗ PS4 not registered yet. In the admin app: Hosts > Register PS4, then type the PIN.": "✗ الـPS4 غير مسجّل بعد. في تطبيق الأدمن: الهوستات ← تسجيل الـPS4 ثم اكتب الـPIN.",
    "Locked. Try again in a few minutes.": "مقفل. حاول بعد دقائق.",
    "Use at least 4 digits": "استخدم 4 أرقام على الأقل",
    "Wrong code": "الرمز خاطئ",
    "Enter the lock code to open Host mode.": "اكتب رمز القفل لفتح وضع الهوست.",
    "Set a lock code (4 digits or more). You will need it every time you open Host mode.": "حدّد رمز قفل (4 أرقام أو أكثر). ستحتاجه كل مرة تفتح فيها وضع الهوست.",
    "Lock code": "رمز القفل",
    "New lock code": "رمز قفل جديد",
    "This deletes the lock code and the saved host key. Link the host again with the setup QR from the admin app.": "سيتم حذف رمز القفل ومفتاح الهوست المحفوظ. اربط الهوست من جديد بكود QR من تطبيق الأدمن.",
    "Forgot the code? Reset Host mode": "نسيت الرمز؟ إعادة ضبط وضع الهوست",
    "Reset Host mode?": "إعادة ضبط وضع الهوست؟",
    "Reset": "إعادة ضبط",
    "Cancel": "إلغاء",
    "The lock code and the host key are deleted. You will set a new code and scan the setup QR again.": "تم حذف رمز القفل ومفتاح الهوست. ستحدد رمزاً جديداً وتمسح كود QR من جديد.",
    "Close": "إغلاق",
    "Hosting": "يستضيف",
    "Not hosting": "لا يستضيف",
    "Stop hosting": "إيقاف الاستضافة",
    "Start hosting": "بدء الاستضافة",
    "Status": "الحالة",
    "Keep this screen open and the phone plugged in while hosting.": "اترك هذه الشاشة مفتوحة والتلفون موصولاً بالشاحن أثناء الاستضافة.",
    "Setup": "الإعداد",
    "Host key": "مفتاح الهوست",
    "PS4 IP address": "عنوان الـPS4 (IP)",
    "FTP port (2121)": "منفذ FTP (2121)",
    "Checking…": "جاري الفحص…",
    "Check setup": "فحص الإعداد",
    "Scan setup QR": "مسح كود QR للإعداد",
    "Scan QR from a photo": "مسح QR من صورة في الاستديو",
    "No QR code found in the photo": "لم نجد كود QR في الصورة",
    "This is not a CloudStation setup QR": "هذا ليس كود إعداد CloudStation",
    "Only the PIN from the PS4 is needed, once. The address and Account ID are remembered.": "تحتاج فقط PIN من الـPS4 مرة واحدة. العنوان وAccount ID يُحفظان.",
    "Register PS4 (PIN only)": "تسجيل الـPS4 (PIN فقط)",
    "Link PSN account (games list)": "ربط حساب PSN (قائمة الألعاب)",
    "Linking…": "جاري الربط…",
    "Reading games…": "جاري قراءة الألعاب…",
    "Scan games from PS4": "قراءة الألعاب من الـPS4",
    "The host phone does not know the PS4 address yet": "تلفون الهوست لا يعرف عنوان الـPS4 بعد",
    "PS4 is in rest mode": "الـPS4 في وضع الراحة",
    "PS4 not reachable": "لا يمكن الوصول للـPS4",
    "PS4 status unknown": "حالة الـPS4 غير معروفة",
    "The PS4 host is offline right now": "هوست الـPS4 غير متصل الآن",
    "No games yet.\nThe owner has to link a PSN account on the host phone.": "لا توجد ألعاب بعد.\nعلى المالك إضافة الألعاب من تطبيق الأدمن.",
    "Loading…": "جاري التحميل…",
    "This game is open on the PS4 now. You will join it.": "هذه اللعبة مفتوحة على الـPS4 الآن. ستنضم إليها.",
    "The PS4 home opens, then pick this game.": "تفتح الشاشة الرئيسية للـPS4 ثم اختر هذه اللعبة.",
    "Search games": "ابحث عن لعبة",
    "PS4 is busy": "الـPS4 مشغول",
    "Join the queue": "انتظر دوري",
    "Leave the queue": "خروج من الدور",
    "Devices": "الأجهزة",
    "Games": "الألعاب",
    "Play": "العب",
    "Press Play to open this game on the PS4.": "اضغط «العب» لفتح هذه اللعبة على الـPS4.",
    "Opening the game on the PS4…": "جارٍ فتح اللعبة على الـPS4…",
    "Back": "رجوع",
    "No games found in the PS4 folders": "لم نجد ألعاباً في مجلدات الـPS4",
    "Guide": "الدليل",
    "✓ PS4 found at ": "✓ تم العثور على الـPS4 على ",
    "games sent to CloudStation": "لعبة أُرسلت إلى CloudStation",
    "Wrong host key. Scan the setup QR from the admin app again.": "مفتاح الهوست خاطئ. امسح كود QR من تطبيق الأدمن من جديد.",
]

private let csAr2: [String: String] = [
    "No game is open now": "لا توجد لعبة مفتوحة الآن",
    "Ready": "جاهز", "Standby": "وضع الراحة",
    "Screen orientation": "اتجاه الشاشة", "Portrait": "طولي", "Landscape": "عرضي", "Games always play in landscape": "اللعب يكون دائماً بالعرض",
    "Open CloudStation on the PS4 automatically": "فتح CloudStation على الـPS4 تلقائياً", "When a controller connects during play": "عند توصيل يد أثناء اللعب", "Error": "خطأ",
    "Two players": "لاعبان", "Signal sent. The PS4 opens CloudStation-4 in a moment.": "أُرسلت الإشارة. سيفتح الـPS4 تطبيق CloudStation-4 بعد لحظة.", "Press Play first, then try again.": "اضغط «العب» أولاً ثم أعد المحاولة.",
    "Who's playing?": "من يلعب؟", "Add account": "إضافة حساب", "Switch account": "تبديل الحساب", "Remove from this phone": "إزالة من هذا الهاتف",
    "PS4 is on": "الـPS4 يعمل", "Another game is open now:": "لعبة أخرى مفتوحة الآن:", "Last played": "آخر لعب", "Game ID": "معرّف اللعبة",
    "Language": "اللغة",
    "Changes the language of the whole app": "يغيّر لغة التطبيق كله",
    "Mute sound": "كتم الصوت",
    "Turns off the game sound on this device": "يوقف صوت اللعبة على هذا الجهاز",
    "Low quality": "جودة منخفضة",
    "Direct": "مباشر", "Direct connection": "اتصال مباشر",
    "Faster stream between the two phones. Each phone sees the other's internet address.": "بث أسرع بين الهاتفين. يرى كل هاتف عنوان الإنترنت للآخر.",
    "540p, 30 fps, 2.5 Mbps: smoother on a slow connection": "540p و30 إطاراً و2.5 ميغابت: أسلس مع الإنترنت البطيء",
    "Stream options": "خيارات البث",
    "Auto": "تلقائي",
    "Address": "العنوان",
    "games": "لعبة",
    "Registering": "جارٍ تسجيل",
    "registered successfully!": "تم التسجيل بنجاح!",
    "This will remove the console entry and permanently delete all saved registration and encryption keys for": "سيحذف هذا الجهاز من القائمة ويمسح نهائياً مفاتيح التسجيل والتشفير المحفوظة لـ",
    "You will need to re-register to connect again.": "ستحتاج إلى التسجيل من جديد للاتصال.",
    "Are you sure you want to remove the console entry for": "هل تريد فعلاً حذف الجهاز",
    "8-digit PIN": "PIN من 8 أرقام",
    "About": "حول التطبيق",
    "About obtaining your Account ID, see": "لمعرفة كيفية الحصول على Account ID راجع",
    "Account": "الحساب",
    "Actions": "إجراءات",
    "Adaptive Triggers": "الأزرار التكيفية",
    "Add Now": "أضف الآن",
    "Add to Library": "أضف إلى المكتبة",
    "App Store billing is not available here. Use the link below to open PayPal.": "الدفع عبر App Store غير متاح هنا. استخدم الرابط أدناه لفتح PayPal.",
    "Auto (Best Ping)": "تلقائي (أفضل ping)",
    "Auto Register": "تسجيل تلقائي",
    "Auto-registration requires you to be signed in. Please sign in to continue.": "التسجيل التلقائي يتطلب تسجيل الدخول. سجّل الدخول للمتابعة.",
    "Automatic": "تلقائي",
    "Bitrate": "معدل البت",
    "Broadcast": "بث",
    "Cancel": "إلغاء",
    "Check Status": "فحص الحالة",
    "Choose an amount": "اختر مبلغاً",
    "Close": "إغلاق",
    "Cloud Settings": "إعدادات السحابة",
    "Cloud Streaming Error": "خطأ في البث السحابي",
    "Cloud catalog isn't fully available in your region; some titles may not stream.": "كتالوج السحابة غير متاح كاملاً في منطقتك؛ بعض الألعاب قد لا تعمل.",
    "Codec": "الترميز",
    "Collected log files from previous sessions for debugging": "ملفات سجل من الجلسات السابقة لتشخيص الأخطاء",
    "Connect": "اتصال",
    "Connection": "الاتصال",
    "Connection Error": "خطأ في الاتصال",
    "Console in Standby": "الجهاز في وضع الراحة",
    "Credentials": "بيانات الدخول",
    "Datacenter": "مركز البيانات",
    "Delete": "حذف",
    "Disconnect": "قطع الاتصال",
    "Discovering consoles...": "جارٍ البحث عن الأجهزة...",
    "Donate to support development. Thank you for using CloudStation-4.": "تبرّع لدعم التطوير. شكراً لاستخدامك CloudStation-4.",
    "Done": "تم",
    "DualSense adaptive-trigger resistance (physical DualSense only)": "مقاومة الأزرار التكيفية في DualSense (يد DualSense الفعلية فقط)",
    "Edit": "تعديل",
    "Enjoying CloudStation-4?": "هل يعجبك CloudStation-4؟",
    "Enter this code on the website to link your account.": "أدخل هذا الرمز في الموقع لربط حسابك.",
    "FPS": "الإطارات في الثانية",
    "Favorites": "المفضلة",
    "Game Language": "لغة اللعبة",
    "General": "عام",
    "Gyro / Motion": "الجيروسكوب / الحركة",
    "Host": "الهوست",
    "Host (IP address)": "الهوست (عنوان IP)",
    "Host (IP or broadcast)": "الهوست (IP أو بث)",
    "Host (IP)": "الهوست (IP)",
    "Keep": "إبقاء",
    "Keep CloudStation-4 alive": "إبقاء CloudStation-4 يعمل",
    "Language availability depends on your datacenter's region.": "توفر اللغات يعتمد على منطقة مركز البيانات.",
    "License": "الترخيص",
    "License & Disclaimer": "الترخيص وإخلاء المسؤولية",
    "Light haptic feedback when using on-screen controls": "اهتزاز خفيف عند استخدام أزرار الشاشة",
    "Loading games...": "جارٍ تحميل الألعاب...",
    "Login": "دخول",
    "Login Code": "رمز الدخول",
    "Login opens a browser to sign in. If that doesn't work, try Manual Login.": "الدخول يفتح المتصفح لتسجيل الدخول. إن لم يعمل جرّب الدخول اليدوي.",
    "Manual": "يدوي",
    "Manual Login": "دخول يدوي",
    "Manual Register": "تسجيل يدوي",
    "Maybe later": "لاحقاً",
    "Morning (hex 32)": "Morning (hex 32)",
    "Motion sensors sent to the console for gyro aiming": "حساسات الحركة تُرسل للجهاز للتصويب بالجيروسكوب",
    "No consoles registered.": "لا توجد أجهزة مسجلة.",
    "No games found": "لم يتم العثور على ألعاب",
    "No registered consoles. Register on first connection.": "لا توجد أجهزة مسجلة. سجّل عند أول اتصال.",
    "Not Registered": "غير مسجل",
    "Not all regions support every language. A language only works on datacenters that offer it — if your chosen language isn't applied, pick a datacenter in a matching region.": "ليست كل المناطق تدعم كل اللغات. اللغة تعمل فقط في مراكز البيانات التي توفرها؛ إن لم تُطبَّق لغتك فاختر مركزاً في منطقة مناسبة.",
    "On your console, navigate to": "على جهازك، اذهب إلى",
    "On-Screen Controls": "أزرار الشاشة",
    "Open Browser": "فتح المتصفح",
    "Open PayPal link": "فتح رابط PayPal",
    "Open source and community-maintained.": "مفتوح المصدر وتطوره المجتمع.",
    "Owned Games (PS5)": "الألعاب المملوكة (PS5)",
    "Pick a tier below. You only pay once.": "اختر فئة أدناه. تدفع مرة واحدة فقط.",
    "Play console rumble on this device (Core Haptics on supported iPhones; legacy vibrate otherwise)": "تشغيل اهتزاز اليد على هذا الجهاز (Core Haptics على الأجهزة المدعومة)",
    "Regist Key (hex 32)": "Regist Key (hex 32)",
    "Register": "تسجيل",
    "Register Console": "تسجيل الجهاز",
    "Register a console from the Remote Play tab.": "سجّل جهازاً من تبويب اللعب عن بعد.",
    "Register on first Connection": "التسجيل عند أول اتصال",
    "Registered": "مسجل",
    "Registered Console": "جهاز مسجل",
    "Registered Consoles": "الأجهزة المسجلة",
    "Registration Type": "نوع التسجيل",
    "Remote Connection": "اتصال عن بعد",
    "Remote Play Settings": "إعدادات اللعب عن بعد",
    "Remove": "إزالة",
    "Remove Console?": "إزالة الجهاز؟",
    "Reset": "إعادة ضبط",
    "Reset All Data": "مسح كل البيانات",
    "Reset All Data?": "مسح كل البيانات؟",
    "Reset Everything": "مسح كل شيء",
    "Resolution": "الدقة",
    "Restore purchases": "استعادة المشتريات",
    "Retry": "إعادة المحاولة",
    "Rumble": "الاهتزاز",
    "Rumble Intensity": "قوة الاهتزاز",
    "Scales vibration strength; 100% matches the console": "يضبط قوة الاهتزاز؛ 100% مثل الجهاز",
    "Search games...": "ابحث عن لعبة...",
    "Session Logs": "سجلات الجلسات",
    "Settings": "الإعدادات",
    "Show all": "عرض الكل",
    "Sign In": "تسجيل الدخول",
    "Sign In Required": "تسجيل الدخول مطلوب",
    "Sign Out": "تسجيل الخروج",
    "Sign Out?": "تسجيل الخروج؟",
    "Sign in to your account to access Cloud Play": "سجّل الدخول للوصول إلى اللعب السحابي",
    "Sign in with your account to discover consoles, enable auto-registration, and access Internet Play.": "سجّل الدخول لاكتشاف الأجهزة وتفعيل التسجيل التلقائي واللعب عبر الإنترنت.",
    "Signed In": "مسجّل الدخول",
    "Signed in": "مسجّل الدخول",
    "Not Signed In": "غير مسجّل",
    "Signing in...": "جارٍ تسجيل الدخول...",
    "Signing out removes your account tokens from this device. Your registered consoles will remain.": "تسجيل الخروج يحذف رموز حسابك من هذا الجهاز. أجهزتك المسجلة تبقى.",
    "Stats": "إحصاءات",
    "Status": "الحالة",
    "Stream Ended": "انتهى البث",
    "Streamable Games (PS3/PS4)": "ألعاب قابلة للبث (PS3/PS4)",
    "Submit": "إرسال",
    "Support": "الدعم",
    "Support CloudStation-4": "ادعم CloudStation-4",
    "Support via PayPal": "الدعم عبر PayPal",
    "Swap Cross/Moon and Box/Pyramid Buttons": "تبديل أزرار X/O والمربع/المثلث",
    "Swap face buttons if default mapping is incorrect (e.g. for 8BitDo controllers)": "بدّل الأزرار إذا كان الوضع الافتراضي خاطئاً (مثل أيدي 8BitDo)",
    "The console is currently in standby mode. Do you want to send a Wakeup packet instead of trying to connect immediately?": "الجهاز في وضع الراحة. هل تريد إرسال أمر تشغيل بدل محاولة الاتصال مباشرة؟",
    "The stream has ended.": "انتهى البث.",
    "This can take a while on some networks.": "قد يستغرق هذا وقتاً في بعض الشبكات.",
    "This console is not registered. Would you like to register it?": "هذا الجهاز غير مسجل. هل تريد تسجيله؟",
    "This will permanently delete all registered consoles, account credentials, and saved settings. This cannot be undone.": "سيحذف نهائياً كل الأجهزة المسجلة وبيانات الحساب والإعدادات. لا يمكن التراجع.",
    "Touch Haptics": "اهتزاز اللمس",
    "Touchpad only": "لوحة اللمس فقط",
    "Try a different search term": "جرّب كلمة بحث أخرى",
    "Unable to add this game to your library. The game URL is not available.": "تعذرت إضافة اللعبة إلى مكتبتك. رابط اللعبة غير متوفر.",
    "Valid range: 2000 - 50000 kbps": "النطاق الصحيح: 2000 - 50000 كيلوبت",
    "Verbose Logging": "سجل مفصل",
    "Version": "الإصدار",
    "Video": "الفيديو",
    "Wake Up": "تشغيل",
    "Warning: This logs a LOT! Don't enable for regular use.": "تنبيه: يسجل الكثير! لا تفعّله للاستخدام العادي.",
    "Wipes registered consoles, account credentials, and all settings": "يمسح الأجهزة المسجلة وبيانات الحساب وكل الإعدادات",
    "Would you like to use automatic registration (must be main PS4 console registered to your account)?": "هل تريد استخدام التسجيل التلقائي (يجب أن يكون الـPS4 الأساسي المسجل بحسابك)؟",
    "Would you like to use automatic registration?": "هل تريد استخدام التسجيل التلقائي؟",
    "You will need to sign in again to use online features and auto-registration.": "ستحتاج لتسجيل الدخول من جديد لاستخدام الميزات عبر الإنترنت والتسجيل التلقائي.",
    "to obtain the PIN": "للحصول على PIN",
    "© 2026 Krg. Based on Pylux and chiaki-ng.": "© 2026 Krg. مبني على Pylux و chiaki-ng.",
    "Auto (controller, fall back to phone)": "تلقائي (اليد ثم الهاتف)",
    "Controller only": "اليد فقط",
    "Phone only": "الهاتف فقط",
    "Off": "إيقاف",
]

var csArabic: Bool { (UserDefaults.standard.string(forKey: "cs.lang") ?? "ar") == "ar" }

func csT(_ s: String) -> String { csArabic ? (csAr[s] ?? csAr2[s] ?? s) : s }


// MARK: - Player guide

struct CsGuideView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("cs.lang") private var lang = "ar"

    private var steps: [(String, String)] {
        lang == "ar" ? [
            ("١. احصل على كود الدخول", "اطلب من المالك كود الدخول (أو رابط). الكود يعمل لمدة محددة."),
            ("٢. اكتب الكود", "افتح التطبيق، اكتب الكود في الخانة ثم اضغط «دخول»."),
            ("٣. انتظر الهوست", "التطبيق يبحث عن هوست متاح. إذا كان مشغولاً ستدخل في الطابور وسترى دورك."),
            ("٤. اختر اللعبة", "افتح قائمة الألعاب (أيقونة الذراعين) واضغط على اللعبة ثم «العب»."),
            ("٥. البث", "ستبدأ شاشة الـPS4 بالظهور. استخدم ذراع بلوتوث أو أزرار الشاشة."),
            ("٦. مشاكل شائعة", "«لا يوجد اتصال»: تأكد من إنترنتك. «الهوست غير متصل»: المالك لم يشغّل وضع الهوست. «خطأ 0x00000002»: الـPS4 لم يردّ، أخبر المالك."),
        ] : [
            ("1. Get an access code", "Ask the owner for an access code (or link). It works for a limited time."),
            ("2. Enter the code", "Open the app, type the code and tap Enter."),
            ("3. Wait for the host", "The app looks for a free host. If busy you join the queue and see your turn."),
            ("4. Pick a game", "Open the games list (two-controllers icon), tap a game, then Play."),
            ("5. Stream", "The PS4 screen appears. Use a Bluetooth controller or on-screen buttons."),
            ("6. Common problems", "No connection: check your internet. Host offline: the owner has not started Host mode. Error 0x00000002: the PS4 did not answer, tell the owner."),
        ]
    }

    var body: some View {
        NavigationView {
            List {
                ForEach(0..<steps.count, id: \.self) { i in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(steps[i].0).font(.headline)
                        Text(steps[i].1).font(.subheadline).foregroundColor(.secondary)
                    }.padding(.vertical, 4)
                }
            }
            .navigationTitle(lang == "ar" ? "دليل الاستخدام" : "Guide")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(csT("Close")) { dismiss() } } }
        }
        .environment(\.layoutDirection, lang == "ar" ? .rightToLeft : .leftToRight)
        .preferredColorScheme(.dark)
    }
}


// MARK: - QR scanner (setup code from the admin app)

struct CsQrScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    func makeUIViewController(context: Context) -> CsQrScannerController {
        let c = CsQrScannerController()
        c.onCode = onCode
        return c
    }
    func updateUIViewController(_ uiViewController: CsQrScannerController, context: Context) {}
}

final class CsQrScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    private let session = AVCaptureSession()
    private var done = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let label = UILabel()
        label.text = csT("Scan setup QR")
        label.textColor = .white
        label.textAlignment = .center
        label.frame = CGRect(x: 0, y: 40, width: view.bounds.width, height: 30)
        label.autoresizingMask = [.flexibleWidth]
        AVCaptureDevice.requestAccess(for: .video) { ok in
            DispatchQueue.main.async {
                guard ok, let dev = AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: dev),
                      self.session.canAddInput(input) else {
                    label.text = "Camera not available"
                    self.view.addSubview(label)
                    return
                }
                self.session.addInput(input)
                let out = AVCaptureMetadataOutput()
                if self.session.canAddOutput(out) {
                    self.session.addOutput(out)
                    out.setMetadataObjectsDelegate(self, queue: .main)
                    out.metadataObjectTypes = [.qr]
                }
                let layer = AVCaptureVideoPreviewLayer(session: self.session)
                layer.videoGravity = .resizeAspectFill
                layer.frame = self.view.bounds
                self.view.layer.addSublayer(layer)
                self.view.addSubview(label)
                DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        view.layer.sublayers?.forEach { if $0 is AVCaptureVideoPreviewLayer { $0.frame = view.bounds } }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if session.isRunning { session.stopRunning() }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objs: [AVMetadataObject], from: AVCaptureConnection) {
        guard !done, let o = objs.first as? AVMetadataMachineReadableCodeObject, let s = o.stringValue else { return }
        done = true
        onCode?(s)
    }
}


// MARK: - Send the CloudStation agent to the PS4 (GoldHEN BinLoader 9090 -> elfldr 9021)
enum CsAgentSender {
    static let base = "https://github.com/eab71334-web/CloudStation-4/releases/download/ps4-payload-v7/"

    static func send(_ data: Data, ip: String, port: UInt16) async -> Bool {
        await withCheckedContinuation { cont in
            let conn = NWConnection(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            var done = false
            func finish(_ ok: Bool) {
                if done { return }
                done = true
                conn.cancel()
                cont.resume(returning: ok)
            }
            conn.stateUpdateHandler = { st in
                switch st {
                case .ready:
                    conn.send(content: data, completion: .contentProcessed { err in
                        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { finish(err == nil) }
                    })
                case .failed, .cancelled:
                    finish(false)
                default: break
                }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) { finish(false) }
        }
    }

    static func ping(ip: String) async -> String? {
        await withCheckedContinuation { cont in
            let conn = NWConnection(host: NWEndpoint.Host(ip), port: 8765, using: .tcp)
            var done = false
            func finish(_ s: String?) {
                if done { return }
                done = true
                conn.cancel()
                cont.resume(returning: s)
            }
            conn.stateUpdateHandler = { st in
                switch st {
                case .ready:
                    conn.send(content: "GET /ping HTTP/1.0\r\n\r\n".data(using: .utf8), completion: .contentProcessed { _ in })
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 2048) { d, _, _, _ in
                        finish(d.flatMap { String(data: $0, encoding: .utf8) })
                    }
                case .failed: finish(nil)
                default: break
                }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) { finish(nil) }
        }
    }

    /// Looks through this phone's local network (/24) for a PS4: the CloudStation agent (8765) or Remote Play (9295).
    static func scanSubnet() async -> String? {
        var bases: [String] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifap) == 0, let first = ifap {
            var p: UnsafeMutablePointer<ifaddrs>? = first
            while let cur = p {
                let a = cur.pointee
                if let sa = a.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), (a.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: host)
                        let parts = ip.split(separator: ".")
                        let priv = ip.hasPrefix("192.168.") || ip.hasPrefix("10.") || ip.hasPrefix("172.")
                        if parts.count == 4, priv {
                            let b = parts[0...2].joined(separator: ".")
                            if !bases.contains(b) { bases.append(b) }
                        }
                    }
                }
                p = a.ifa_next
            }
            freeifaddrs(ifap)
        }
        func probe(_ ip: String, _ port: UInt16) async -> Bool {
            await withCheckedContinuation { cont in
                let c = NWConnection(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
                var done = false
                func end(_ ok: Bool) { if !done { done = true; c.cancel(); cont.resume(returning: ok) } }
                c.stateUpdateHandler = { st in
                    if case .ready = st { end(true) }
                    if case .failed = st { end(false) }
                }
                c.start(queue: .global())
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { end(false) }
            }
        }
        for base in bases {
            let hit: String? = await withTaskGroup(of: String?.self) { group in
                for i in 1...254 {
                    let ip = "\(base).\(i)"
                    group.addTask {
                        if await probe(ip, 8765) { return ip }
                        if await probe(ip, 9295) { return ip }
                        return nil
                    }
                }
                for await r in group { if let r = r { group.cancelAll(); return r } }
                return nil
            }
            if let h = hit { CsDiag.log("subnet scan found PS4 at \(h)"); return h }
        }
        CsDiag.log("subnet scan: nothing found in \(bases)")
        return nil
    }

    static func install(ip: String) async -> String {
        guard let l = URL(string: base + "elfldr.bin"), let a = URL(string: base + "cloudstation-agent.elf"),
              let loader = try? await URLSession.shared.data(from: l).0,
              let agent = try? await URLSession.shared.data(from: a).0,
              loader.count > 1000, agent.count > 1000 else {
            return csT("Could not download the agent files. Check the internet.")
        }
        if await ping(ip: ip) != nil { return csT("The agent is already running on the PS4.") }
        guard await send(loader, ip: ip, port: 9090) else {
            return csT("Port 9090 refused. Make sure GoldHEN is loaded on the PS4 (it is after the jailbreak).")
        }
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        guard await send(agent, ip: ip, port: 9021) else {
            return csT("The loader did not answer on port 9021. Try again once.")
        }
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        return await ping(ip: ip) != nil ? csT("Agent is running on the PS4.") : csT("Sent, but the agent does not answer yet. Try again in a few seconds.")
    }
}


// MARK: - Diagnostics (temporary) and background keep-alive
final class CsDiag: ObservableObject {
    static let shared = CsDiag()
    @Published private(set) var text = ""
    private var lines: [String] = []
    private let fmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    static func log(_ msg: String) {
        let t = shared
        DispatchQueue.main.async {
            t.lines.append("\(t.fmt.string(from: Date())) \(msg)")
            if t.lines.count > 60 { t.lines.removeFirst(t.lines.count - 60) }
            t.text = t.lines.suffix(25).joined(separator: "\n")
        }
    }

    /// Opens TCP 9295 (Remote Play) and the agent port, reports what answers.
    static func testPorts(ip: String) async -> String {
        func tcp(_ port: UInt16) async -> Bool {
            await withCheckedContinuation { cont in
                let c = NWConnection(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
                var done = false
                func end(_ ok: Bool) { if !done { done = true; c.cancel(); cont.resume(returning: ok) } }
                c.stateUpdateHandler = { st in
                    if case .ready = st { end(true) }
                    if case .failed = st { end(false) }
                }
                c.start(queue: .global())
                DispatchQueue.global().asyncAfter(deadline: .now() + 4) { end(false) }
            }
        }
        let a = await tcp(9295), b = await tcp(2121), g = await tcp(9090), h = await tcp(8765)
        func m(_ ok: Bool) -> String { ok ? "OK" : "no" }
        return "9295 (Remote Play): \(m(a))\n2121 (FTP): \(m(b))\n9090 (GoldHEN): \(m(g))\n8765 (agent): \(m(h))"
    }
}

import AVFoundation
enum CsKeepAlive {
    private static var player: AVAudioPlayer?
    private static var task: UIBackgroundTaskIdentifier = .invalid

    static func start() {
        if player != nil { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            // one second of silence, looped, keeps the app running in the background
            let rate = 8000, n = rate
            var d = Data()
            func le32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
            func le16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
            d.append("RIFF".data(using: .ascii)!); le32(36 + n * 2)
            d.append("WAVEfmt ".data(using: .ascii)!); le32(16); le16(1); le16(1); le32(rate); le32(rate * 2); le16(2); le16(16)
            d.append("data".data(using: .ascii)!); le32(n * 2)
            d.append(Data(count: n * 2))
            let p = try AVAudioPlayer(data: d)
            p.numberOfLoops = -1
            p.volume = 0.01
            p.prepareToPlay()
            p.play()
            player = p
            CsDiag.log("keep-alive audio started")
        } catch {
            CsDiag.log("keep-alive failed: \(error.localizedDescription)")
        }
        task = UIApplication.shared.beginBackgroundTask(withName: "cs.host") { }
    }

    static func stop() {
        player?.stop()
        player = nil
        if task != .invalid { UIApplication.shared.endBackgroundTask(task); task = .invalid }
    }
}


// MARK: - Stream HUD: time left, connection speed and delay
enum CsNet { static var bytesIn = 0; static var direct = false }

struct CsHud: View {
    @ObservedObject var gate: CloudStationGate
    @State private var mbps = 0.0
    @State private var last = CsNet.bytesIn
    @State private var now = Date()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private func clock(_ s: Int) -> String {
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }

    private var quality: (String, Color) {
        if gate.rttMs == 0 && mbps < 0.1 { return ("…", .gray) }
        if gate.rttMs > 0 && gate.rttMs < 150 && mbps > 2 { return ("●", .green) }
        if gate.rttMs < 350 && mbps > 0.8 { return ("●", .yellow) }
        return ("●", .red)
    }

    var body: some View {
        let left = gate.remainingNow
        HStack(spacing: 10) {
            Text(quality.0).foregroundColor(quality.1)
            Label(left.map { clock($0) } ?? csT("Unlimited"), systemImage: "clock")
                .foregroundColor((left ?? 9999) <= 300 ? .orange : .white)
            Label(String(format: "%.1f Mb/s", mbps), systemImage: "arrow.down.circle")
            if CsNet.direct { Label(csT("Direct"), systemImage: "bolt.fill").foregroundColor(.green) }
            if gate.rttMs > 0 { Label("\(gate.rttMs) ms", systemImage: "wifi") }
        }
        .font(.system(size: 12, weight: .semibold, design: .rounded))
        .foregroundColor(.white)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
        .id(now)
        .onReceive(tick) { t in
            now = t
            let cur = CsNet.bytesIn
            mbps = Double(cur - last) * 8 / 1_000_000
            last = cur
        }
        .alert(csT("5 minutes left"), isPresented: $gate.timeWarning) {
            Button(csT("OK"), role: .cancel) {}
        }
    }
}
