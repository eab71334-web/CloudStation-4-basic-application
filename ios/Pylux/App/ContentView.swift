// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
// Main screen matching Android's MainActivity (two-tab ViewPager with custom toolbar)

import SwiftUI

struct ContentView: View {
    @StateObject private var hostStore = HostStore()
    /// Main tab: 0 = Remote Play, 1 = Cloud Play.
    @State private var selectedTab = 0
    @State private var showSettings = false
    @AppStorage("cs.lang") private var csLang = "ar"
    @State private var showAccountView = false
    @State private var npsso = SecureStore.shared.npsso
    @State private var isLoggedIn = !SecureStore.shared.npsso.isEmpty
    
    // Fixed background color (same for both tabs, matches Cloud Play)
    private let appBgColor = Color(red: 0.06, green: 0.06, blue: 0.09)

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Custom toolbar matching Android's AppBarLayout with island icons
                toolbarView
                sectionPicker

                TabView(selection: $selectedTab) {
                    VStack(spacing: 0) {
                        CsHeroCard()
                        RemotePlayView(isLoggedIn: !npsso.isEmpty) {
                            showAccountView = true
                        }
                        .environmentObject(hostStore)
                    }
                    .tag(0)
                    GamesView()
                        .background(appBgColor)
                        .tag(1)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .id(csLang)
            }
            .background(
                ZStack {
                    LinearGradient(colors: [Color(red: 0.03, green: 0.05, blue: 0.12), Color(red: 0.09, green: 0.07, blue: 0.25)],
                                   startPoint: .top, endPoint: .bottom)
                    Circle().fill(Color(red: 0.25, green: 0.4, blue: 1).opacity(0.10)).frame(width: 420).offset(x: 160, y: -240)
                    Circle().fill(Color(red: 0.5, green: 0.25, blue: 0.9).opacity(0.10)).frame(width: 460).offset(x: -180, y: 320)
                }.ignoresSafeArea()
            )
            .preferredColorScheme(.dark)
            .onAppear {
                let storedNpsso = SecureStore.shared.npsso
                if !storedNpsso.isEmpty {
                    hostStore.exchangeNpssoAndDiscover(storedNpsso)
                }
            }
        }
        .sheet(isPresented: $showSettings, onDismiss: {
            // Re-check NPSSO after settings close in case the user just signed in
            let freshNpsso = SecureStore.shared.npsso
            if freshNpsso != npsso {
                npsso = freshNpsso
                if !freshNpsso.isEmpty {
                    hostStore.exchangeNpssoAndDiscover(freshNpsso)
                }
            }
        }) {
            NavigationStack {
                SettingsView()
                    .environment(\.layoutDirection, csLang == "ar" ? .rightToLeft : .leftToRight)
                    .environmentObject(hostStore)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(csT("Done")) { showSettings = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showAccountView, onDismiss: {
            // Re-check NPSSO after account view closes in case the user just signed in
            let freshNpsso = SecureStore.shared.npsso
            if freshNpsso != npsso {
                npsso = freshNpsso
                isLoggedIn = !freshNpsso.isEmpty
                if !freshNpsso.isEmpty {
                    hostStore.exchangeNpssoAndDiscover(freshNpsso)
                }
            }
        }) {
            NavigationStack {
                AccountView(isLoggedIn: $isLoggedIn)
                    .environmentObject(hostStore)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(csT("Done")) { showAccountView = false }
                        }
                    }
            }
        }
    }

    // MARK: - Custom toolbar matching Android's MaterialToolbar with island layout
    
    // Pylux blue accent color from logo
    private let pyluxBlue = Color(red: 0.0, green: 0.62, blue: 0.89)  // #009FE3
    private let pyluxBlueGlow = Color(red: 0.0, green: 0.62, blue: 0.89).opacity(0.3)

    private var toolbarView: some View {
        // Overlay layout: title is absolutely centered over the full bar width,
        // independent of the left/right island sizes.
        ZStack {
            // Centered title with subtle glow
            Image("PyluxLogo")
                .resizable()
                .renderingMode(.original)
                .aspectRatio(contentMode: .fit)
                .frame(height: 46)
                .frame(maxWidth: .infinity)
                .shadow(color: pyluxBlueGlow, radius: 8, x: 0, y: 0)

            // Left and right islands pinned to edges
            HStack(spacing: 0) {
                Spacer()

                // Right island: Action icons with blue accent
                HStack(spacing: 0) {
                    if selectedTab == 0 {
                        Button {
                            hostStore.setDiscoveryActive(!hostStore.discoveryActive)
                        } label: {
                            Image(systemName: hostStore.discoveryActive ? "wifi" : "wifi.slash")
                                .font(.system(size: 16))
                                .foregroundColor(hostStore.discoveryActive ? pyluxBlue : .white.opacity(0.7))
                                .frame(width: 44, height: 40)
                        }
                    }
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 16))
                            .foregroundColor(.white.opacity(0.7))
                            .frame(width: 44, height: 40)
                    }
                }
                .padding(.horizontal, 3)
                .frame(height: 46)
                .background(
                    Capsule()
                        .fill(Color.white.opacity(0.08))
                        .overlay(
                            Capsule()
                                .strokeBorder(pyluxBlue.opacity(0.25), lineWidth: 1)
                        )
                        .shadow(color: pyluxBlueGlow.opacity(0.4), radius: 4, x: 0, y: 0)
                )
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 56)
        .background(Color.clear)
    }

    /// "Devices | Games" switch under the logo.
    private var sectionPicker: some View {
        HStack(spacing: 4) {
            sectionButton(csT("Devices"), icon: "gamecontroller.fill", tab: 0)
            sectionButton(csT("Games"), icon: "square.grid.2x2.fill", tab: 1)
        }
        .padding(3)
        .background(Capsule().fill(Color.white.opacity(0.08)))
        .padding(.bottom, 4)
        .environment(\.layoutDirection, csLang == "ar" ? .rightToLeft : .leftToRight)
    }

    private func sectionButton(_ title: String, icon: String, tab: Int) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { selectedTab = tab }
        } label: {
            Label(title, systemImage: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(selectedTab == tab ? .white : .white.opacity(0.55))
                .padding(.horizontal, 18)
                .frame(height: 30)
                .background(Capsule().fill(selectedTab == tab ? pyluxBlue : Color.clear))
        }
    }

}

#Preview {
    ContentView()
}
