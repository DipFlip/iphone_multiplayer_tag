import SwiftUI

struct ContentView: View {
    @StateObject private var store = GameStore()

    var body: some View {
        ZStack {
            ARGameView(store: store)
                .ignoresSafeArea()

            CrosshairView()

            HUDOverlay(store: store)

            DamageFlashOverlay(trigger: store.hitFeedbackTrigger)

            if store.phase == .lobby {
                LobbyOverlay(store: store)
            }

            if store.phase == .roundEnded {
                RoundEndedOverlay(store: store)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            store.startNetworking()
        }
    }
}

private struct HUDOverlay: View {
    @ObservedObject var store: GameStore

    var body: some View {
        VStack(spacing: 0) {
            topBar
                .padding(.horizontal, 16)
                .padding(.top, 12)

            Spacer()

            if store.phase == .inRound {
                shootControls
                    .padding(.horizontal, 24)
                    .padding(.bottom, 26)
            }
        }
    }

    private var topBar: some View {
        HStack(alignment: .top, spacing: 12) {
            healthPanel
            Spacer(minLength: 8)
            scorePanel
        }
    }

    private var healthPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("HP \(store.localPlayer.health)")
                .font(.system(size: 22, weight: .black, design: .rounded))
                .monospacedDigit()
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.18))
                    Capsule()
                        .fill(healthColor)
                        .frame(width: max(0, proxy.size.width * CGFloat(store.localPlayer.health) / CGFloat(GameConstants.maxHealth)))
                }
            }
            .frame(width: 128, height: 10)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var scorePanel: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text("Score")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white.opacity(0.7))
            Text("\(store.localPlayer.score) / \(GameConstants.winningScore)")
                .font(.system(size: 22, weight: .black, design: .rounded))
                .monospacedDigit()
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var shootControls: some View {
        VStack(spacing: 12) {
            scoreboardStrip

            Button(action: store.shoot) {
                HStack(spacing: 12) {
                    Image(systemName: shootIconName)
                        .font(.system(size: 28, weight: .black))
                    Text(shootTitle)
                        .font(.system(size: 24, weight: .black, design: .rounded))
                }
                .foregroundStyle(store.canShoot ? .black : .white.opacity(0.75))
                .frame(maxWidth: .infinity, minHeight: 76)
                .background(shootBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: store.canShoot ? store.localPlayer.color.swiftUIColor.opacity(0.7) : .clear, radius: 18)
            }
            .disabled(!store.canShoot)
            .accessibilityLabel("Shoot")
        }
    }

    private var scoreboardStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(store.sortedPlayers) { player in
                HStack(spacing: 8) {
                    Circle()
                        .fill(player.color.swiftUIColor)
                        .frame(width: 9, height: 9)
                    Text(player.displayName)
                        .lineLimit(1)
                        .font(.caption.weight(.semibold))
                    Text("\(player.score)")
                        .font(.caption.monospacedDigit().weight(.black))
                }
                .foregroundStyle(player.status == .disconnected ? .white.opacity(0.45) : .white)
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .frame(maxWidth: 190, alignment: .leading)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var shootTitle: String {
        switch store.shootStatus {
        case .ready:
            return "SHOOT"
        case .cooldown:
            return "RECHARGING"
        case .tracking:
            return "TRACKING"
        case .respawning:
            return "RESPAWNING"
        case .notInRound:
            return "WAITING"
        }
    }

    private var shootIconName: String {
        store.canShoot ? "scope" : "hourglass"
    }

    private var shootBackground: Color {
        store.canShoot ? store.localPlayer.color.swiftUIColor : .black.opacity(0.58)
    }

    private var healthColor: Color {
        switch store.localPlayer.health {
        case 60...:
            return .green
        case 30..<60:
            return .yellow
        default:
            return .red
        }
    }
}

private struct LobbyOverlay: View {
    @ObservedObject var store: GameStore
    @State private var nameText = ""

    var body: some View {
        VStack {
            Spacer()
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("AR Tag")
                        .font(.title2.weight(.black))
                    Text("Host: \(store.hostName)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.7))
                }

                nameReadyRow

                VStack(spacing: 8) {
                    ForEach(store.sortedPlayers) { player in
                        playerRow(player)
                    }
                }

                Text(store.statusText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.72))
            }
            .padding(16)
            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 18)
            .padding(.bottom, 28)
        }
        .onAppear {
            nameText = store.localPlayer.displayName
        }
    }

    private var nameReadyRow: some View {
        HStack(spacing: 10) {
            TextField("Name", text: $nameText)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                .font(.headline.weight(.bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 12)
                .frame(height: 48)
                .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            Button {
                store.setDisplayName(nameText)
                store.setReady(true)
            } label: {
                HStack(spacing: 7) {
                    if store.localPlayer.isReady {
                        Image(systemName: "checkmark")
                    }
                    Text("READY")
                }
                .font(.headline.weight(.black))
                .foregroundStyle(.black)
                .frame(width: 112, height: 48)
                .background(store.localPlayer.color.swiftUIColor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private func playerRow(_ player: PlayerState) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(player.color.swiftUIColor)
                .frame(width: 12, height: 12)
            Text(player.displayName)
                .font(.callout.weight(.bold))
                .lineLimit(1)
            Spacer()
            Image(systemName: player.isReady ? "checkmark.circle.fill" : "clock")
                .foregroundStyle(player.isReady ? player.color.swiftUIColor : .white.opacity(0.55))
            trackingIcon(for: player)
        }
        .foregroundStyle(player.status == .disconnected ? .white.opacity(0.45) : .white)
    }

    private func trackingIcon(for player: PlayerState) -> some View {
        let name: String
        let color: Color
        switch player.trackingStatus {
        case .colocalized:
            name = "dot.radiowaves.left.and.right"
            color = .green
        case .localizing:
            name = "location.magnifyingglass"
            color = .yellow
        case .stale:
            name = "exclamationmark.triangle"
            color = .orange
        case .unknown:
            name = "questionmark.circle"
            color = .white.opacity(0.55)
        }
        return Image(systemName: name).foregroundStyle(color)
    }
}

private struct RoundEndedOverlay: View {
    @ObservedObject var store: GameStore

    var body: some View {
        VStack {
            Spacer()
            VStack(spacing: 12) {
                Text(winnerText)
                    .font(.title.weight(.black))
                    .multilineTextAlignment(.center)

                ForEach(store.sortedPlayers) { player in
                    HStack {
                        Circle().fill(player.color.swiftUIColor).frame(width: 10, height: 10)
                        Text(player.displayName).lineLimit(1)
                        Spacer()
                        Text("\(player.score)")
                            .monospacedDigit()
                            .fontWeight(.black)
                    }
                    .font(.callout.weight(.semibold))
                }

                Button {
                    store.setReady(true)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.clockwise")
                        Text("READY")
                    }
                    .font(.headline.weight(.black))
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(store.localPlayer.color.swiftUIColor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .accessibilityLabel("Ready for next round")
            }
            .padding(18)
            .background(.black.opacity(0.70), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 28)
            .padding(.bottom, 42)
        }
    }

    private var winnerText: String {
        guard let winnerID = store.roundWinnerID,
              let winner = store.players[winnerID]
        else {
            return "Round Over"
        }
        return "\(winner.displayName) Wins"
    }
}

private struct DamageFlashOverlay: View {
    let trigger: Int
    @State private var opacity = 0.0

    var body: some View {
        Color.red
            .opacity(opacity)
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .onChange(of: trigger) { _, value in
                guard value > 0 else { return }
                flash()
            }
    }

    private func flash() {
        withAnimation(.easeOut(duration: 0.04)) {
            opacity = 0.42
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            withAnimation(.easeOut(duration: 0.35)) {
                opacity = 0
            }
        }
    }
}

private struct CrosshairView: View {
    var body: some View {
        ZStack {
            Circle()
                .stroke(.white.opacity(0.9), lineWidth: 2)
                .frame(width: 34, height: 34)
            Rectangle()
                .fill(.white.opacity(0.9))
                .frame(width: 2, height: 52)
            Rectangle()
                .fill(.white.opacity(0.9))
                .frame(width: 52, height: 2)
            Circle()
                .fill(.white)
                .frame(width: 5, height: 5)
        }
        .shadow(color: .black.opacity(0.6), radius: 4)
        .allowsHitTesting(false)
    }
}

#Preview {
    ContentView()
}
