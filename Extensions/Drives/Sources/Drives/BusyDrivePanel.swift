import AppKit
import SwiftUI
import XNotchKit

/// What a drive that wouldn't eject is waiting on: the apps and processes
/// holding it, each with a way to quit it, and Force Eject once nothing the
/// user can quit is left. It follows along as they quit, and the eject goes
/// ahead by itself when the last one does.
struct BusyDrivePanel: View {
    let drive: Drive
    let blockage: DriveBlockage
    let isEjecting: Bool
    let onQuit: (DiskUser) -> Void
    let onRetry: () -> Void
    let onForce: () -> Void
    let onDismiss: () -> Void

    private static let red = Color(red: 1, green: 0.39, blue: 0.35)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            users
            Spacer(minLength: 0)
            actions
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            RoundedRectangle(cornerRadius: KitStyle.tileCornerRadius, style: .continuous).fill(KitStyle.fill)
        }
        .overlay {
            RoundedRectangle(cornerRadius: KitStyle.tileCornerRadius, style: .continuous).strokeBorder(KitStyle.stroke)
        }
        .animation(KitMotion.content, value: blockage)
        .animation(KitMotion.content, value: isEjecting)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 11) {
            PulsingDriveIcon(url: drive.url, isPulsing: !isEjecting && (blockage.isScanning || !blockage.users.isEmpty))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(KitStyle.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(KitStyle.secondaryText)
                    .lineLimit(1)
            }
            .contentTransition(.opacity)
            .frame(maxWidth: .infinity, alignment: .leading)
            CloseButton(action: onDismiss)
        }
    }

    private var title: String {
        if isEjecting { return "Ejecting “\(drive.name)”…" }
        if blockage.isScanning { return "Checking what's using “\(drive.name)”…" }
        if blockage.users.isEmpty { return "Nothing seems to be using “\(drive.name)”" }
        return "“\(drive.name)” is in use"
    }

    private var subtitle: String {
        if isEjecting { return "Hold on a moment." }
        if blockage.isScanning { return "Looking at what has files open on it." }
        if blockage.users.isEmpty { return "macOS still won't let go of it. You can force it out." }
        if blockage.offersForce { return "These can't be quit from here. Force eject, or try again later." }
        let count = blockage.users.filter(\.isQuittable).count
        return count == 1 ? "Quit it and the drive ejects by itself." : "Quit them and the drive ejects by itself."
    }

    // MARK: Users

    @ViewBuilder
    private var users: some View {
        if !blockage.users.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(blockage.users.enumerated()), id: \.element.id) { index, user in
                        UserChip(user: user, isQuitting: blockage.quitting.contains(user.pid),
                                 onQuit: { onQuit(user) })
                            .transition(.asymmetric(
                                insertion: .scale(scale: 0.6).combined(with: .opacity).combined(with: .offset(y: 6)),
                                removal: .scale(scale: 0.4).combined(with: .opacity)))
                            .animation(KitMotion.content.delay(Double(index) * 0.06), value: blockage.users.map(\.id))
                    }
                }
                .padding(.vertical, 1)
            }
            .scrollDisabled(blockage.users.count <= 2)
        }
    }

    // MARK: Actions

    private var actions: some View {
        HStack(spacing: 6) {
            Spacer(minLength: 0)
            PanelButton(title: "Try Again", symbol: "arrow.clockwise", tint: nil, isEnabled: !isEjecting,
                        action: onRetry)
            if blockage.offersForce {
                PanelButton(title: "Force Eject", symbol: "eject.fill", tint: Self.red, isEnabled: !isEjecting,
                            action: onForce)
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
            }
        }
    }
}

/// Finder's icon for the volume, with rings going out from it while the drive is held.
private struct PulsingDriveIcon: View {
    let url: URL
    let isPulsing: Bool

    @State private var phase = false

    var body: some View {
        ZStack {
            if isPulsing {
                ForEach(0..<2, id: \.self) { ring in
                    Circle()
                        .stroke(Color(hex: DrivesExtension.tint) ?? .orange, lineWidth: 1.5)
                        .scaleEffect(phase ? 1.7 : 0.8)
                        .opacity(phase ? 0 : 0.7)
                        .animation(.easeOut(duration: 1.6).repeatForever(autoreverses: false).delay(Double(ring) * 0.8),
                                   value: phase)
                }
                .transition(.opacity)
            }
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 30, height: 30)
                .shadow(color: .black.opacity(0.4), radius: 3, y: 1.5)
        }
        .frame(width: 34, height: 34)
        .onAppear { phase = true }
    }
}

/// One process holding the drive: its icon, its name, what it holds there and, for an app, Quit.
struct UserChip: View {
    let user: DiskUser
    let isQuitting: Bool
    let onQuit: () -> Void

    var body: some View {
        NotchHoverReader { hovered in
            HStack(spacing: 7) {
                icon
                VStack(alignment: .leading, spacing: 1) {
                    Text(user.name.count > 22 ? user.name.prefix(21) + "…" : user.name)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(KitStyle.primaryText)
                        .lineLimit(1)
                    if let detail = user.detail {
                        Text(detail)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(KitStyle.tertiaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: 130, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
                if user.isQuittable {
                    quitButton(hovered: hovered)
                }
            }
            .padding(.leading, 6)
            .padding(.trailing, user.isQuittable ? 4 : 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(hovered ? KitStyle.hoverFill : KitStyle.fill))
            .overlay(Capsule().strokeBorder(KitStyle.stroke))
            .opacity(isQuitting ? 0.55 : 1)
            .animation(KitMotion.content, value: hovered)
            .help(user.isQuittable ? "\(user.name) has files open on the drive" : "\(user.name) (pid \(user.pid))")
        }
    }

    private var icon: some View {
        Group {
            if let appURL = user.appURL {
                Image(nsImage: NSWorkspace.shared.icon(forFile: appURL.path))
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(KitStyle.secondaryText)
            }
        }
        .frame(width: 22, height: 22)
    }

    private func quitButton(hovered: Bool) -> some View {
        Button(action: onQuit) {
            ZStack {
                if isQuitting {
                    ProgressView().controlSize(.mini).tint(.white)
                } else {
                    Text("Quit")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(hovered ? 0.95 : 0.75))
                }
            }
            .frame(width: 38, height: 20)
            .background(Capsule().fill(.white.opacity(hovered ? 0.18 : 0.1)))
            .contentShape(Capsule())
        }
        .buttonStyle(PressScaleStyle())
        .disabled(isQuitting)
    }
}

private struct PanelButton: View {
    let title: String
    let symbol: String
    let tint: Color?
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        NotchHoverReader { hovered in
            Button(action: action) {
                Label(title, systemImage: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint == nil ? Color.white.opacity(0.85) : Color.white)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(Capsule().fill(fill(hovered: hovered)))
                    .contentShape(Capsule())
            }
            .buttonStyle(PressScaleStyle())
            .disabled(!isEnabled)
            .opacity(isEnabled ? 1 : 0.5)
            .animation(KitMotion.content, value: hovered)
        }
    }

    private func fill(hovered: Bool) -> Color {
        guard let tint else { return .white.opacity(hovered ? 0.16 : 0.09) }
        return tint.opacity(hovered ? 0.95 : 0.8)
    }
}

private struct CloseButton: View {
    let action: () -> Void

    var body: some View {
        NotchHoverReader { hovered in
            Button(action: action) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(hovered ? 0.9 : 0.5))
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(.white.opacity(hovered ? 0.14 : 0.06)))
                    .contentShape(Circle())
            }
            .buttonStyle(PressScaleStyle())
            .help("Keep the drive and close this")
        }
    }
}
