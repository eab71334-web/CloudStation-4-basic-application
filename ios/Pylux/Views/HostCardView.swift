// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Host card matching Android's item_display_host.xml

import SwiftUI

struct HostCardView: View {
    let host: DisplayHost
    /// Picture and name of the game behind the card (open or last played on the console).
    var art: URL?
    var gameName: String = ""
    var onTap: () -> Void = {}
    var onWakeup: (() -> Void)?
    var onEdit: (() -> Void)?
    var onDelete: (() -> Void)?

    private var state: PyluxDiscoveryHostState? {
        if case .discovered(let dh) = host { return dh.discoveredHost.state }
        return nil
    }
    private var canWake: Bool { state == .standby && host.isRegistered }

    private var title: String {
        if case .discovered(let dh) = host, let name = dh.discoveredHost.runningAppName, !name.isEmpty { return name }
        return gameName.isEmpty ? (host.name ?? "PlayStation") : gameName
    }

    private var status: (String, Color) {
        if state == .ready { return (csT("Ready"), .green) }
        if state == .standby { return (csT("Standby"), .orange) }
        if !host.isRegistered { return (csT("Not Registered"), .orange) }
        if case .psn = host { return (csT("Remote Connection"), .blue) }
        return (csT("Registered"), .gray)
    }

    private var address: String {
        if case .psn = host { return "PSN" }
        return host.hostAddress
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            CsGameImage(url: art)
                .background(
                    LinearGradient(
                        colors: [Color(red: 0.07, green: 0.2, blue: 0.5), Color(red: 0.3, green: 0.2, blue: 0.65)],
                        startPoint: .topLeading, endPoint: .bottomTrailing))
            LinearGradient(colors: [Color.black.opacity(0.6), .clear, Color.black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Spacer(minLength: 0)
                bottomBar
            }
            .padding(14)
        }
        .frame(height: 250)
        .contentShape(RoundedRectangle(cornerRadius: 28))
        .clipShape(RoundedRectangle(cornerRadius: 28))
        .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
        .onTapGesture { onTap() }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .contextMenu {
            if host.isRegistered {
                Button { onWakeup?() } label: {
                    Label(csT("Wake Up"), systemImage: "power")
                }
            }
            if case .manual = host {
                Button { onEdit?() } label: {
                    Label(csT("Edit"), systemImage: "pencil")
                }
                Button(role: .destructive) { onDelete?() } label: {
                    Label(csT("Delete"), systemImage: "trash")
                }
            }
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "logo.playstation")
                .font(.system(size: 26))
                .foregroundColor(.white)
            VStack(alignment: .leading, spacing: 2) {
                Text(host.name ?? (host.isPS5 ? "PS5" : "PS4"))
                    .font(.subheadline.weight(.bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Circle().fill(status.1).frame(width: 7, height: 7)
                    Text(status.0).font(.caption2).foregroundColor(.white.opacity(0.9))
                }
                if !address.isEmpty {
                    Text(address).font(.caption2).foregroundColor(.white.opacity(0.65))
                }
            }
            Spacer(minLength: 4)
            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                if canWake { onWakeup?() } else { onTap() }
            } label: {
                Label(canWake ? csT("Wake Up") : csT("Play"), systemImage: canWake ? "power" : "play.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 18).frame(height: 42)
                    .background(Color.white, in: Capsule())
            }
        }
        .padding(12)
        .csGlass(RoundedRectangle(cornerRadius: 22))
    }
}
