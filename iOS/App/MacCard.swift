import SwiftUI

// The home screen's Mac card, shared by the iOS app and the Mac viewer.

struct HomeGlassCard: ViewModifier {
    var online: Bool
    func body(content: Content) -> some View {
        content
            .modifier(HomeGlassShape(shape: RoundedRectangle(cornerRadius: 38, style: .continuous),
                                     fill: online ? 0.09 : 0.06, border: online ? 0.22 : 0.16, interactive: false))
            .shadow(color: .black.opacity(online ? 0.42 : 0.38), radius: 30, y: 28)
    }
}

struct HomeGlassShape<S: InsettableShape>: ViewModifier {
    var shape: S, fill: Double, border: Double, interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewBuilder func body(content: Content) -> some View {
        let edged = content.overlay {
            shape.strokeBorder(LinearGradient(colors: [.white.opacity(border + 0.16), .white.opacity(border * 0.5)],
                                              startPoint: .top, endPoint: .bottom), lineWidth: 1)
                .allowsHitTesting(false)
        }
        if reduceTransparency {
            edged.background(Color(white: 0.11), in: shape)
        } else if #available(iOS 26.0, macOS 26.0, *) {
            edged.glassEffect(interactive ? .regular.tint(.white.opacity(fill)).interactive() : .regular.tint(.white.opacity(fill)), in: shape)
        } else {
            edged.background(.white.opacity(fill), in: shape).background(.ultraThinMaterial, in: shape)
        }
    }
}

/// The picture at the top of a Mac card. Online Macs get the design's small desktop illustration; it is a
/// placeholder, not a capture of the Mac's screen.
struct HomeMacPreview: View {
    let availability: MacAvailability
    var body: some View {
        ZStack {
            // While the first check runs, show the usual picture: a spinner here flashed on every launch.
            if availability == .available || availability == .checking {
                LinearGradient(colors: [Color(hex: 0xFF9D6C), Color(hex: 0xC8509E), Color(hex: 0x4A3FB8)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                HomeDesktopArt()
            } else {
                LinearGradient(colors: [Color(hex: 0x5A4A6A), Color(hex: 0x3A3350), Color(hex: 0x262A48)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                VStack(spacing: 10) {
                    Image(systemName: availability == .pairingRequired ? "key" : "moon").font(.system(size: 34, weight: .regular))
                    Text(Self.previewTitle(availability)).font(.system(size: 15, weight: .semibold))
                }.foregroundStyle(.white.opacity(0.85))
            }
        }
        .frame(height: 188).frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous)
            .strokeBorder(.white.opacity(availability == .available || availability == .checking ? 0.25 : 0.16), lineWidth: 1))
        .accessibilityHidden(true)
    }
    static func symbol(for name: String) -> String {
        let n = name.lowercased()
        if n.contains("macbook") { return "laptopcomputer" }
        if n.contains("mini") { return "macmini.fill" }
        if n.contains("imac") { return "desktopcomputer" }
        if n.contains("mac pro") { return "macpro.gen3.fill" }
        return "macstudio.fill"
    }
    static func dotColor(_ a: MacAvailability) -> Color {
        switch a {
        case .available: Color(hex: 0x34D058)
        case .unreachable: Color(hex: 0xFF6B5E)
        case .checking, .pairingRequired: Color(hex: 0x9A9AA6)
        }
    }
    static func statusLine(_ a: MacAvailability, address: String) -> String {
        switch a {
        case .available: "Available · \(address.hasPrefix("100.") ? "Tailscale" : "Local network")"
        case .unreachable: "Unreachable · Check Tailscale or Wi-Fi"
        case .checking: "Checking…"
        case .pairingRequired: "Pairing required"
        }
    }
    static func previewTitle(_ a: MacAvailability) -> String {
        switch a {
        case .unreachable: "Asleep or offline"
        default: "Pair again"
        }
    }
}

/// Menu bar, two windows and a dock, sized from the design mockup.
struct HomeDesktopArt: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            HStack(spacing: 6) {
                Circle().fill(.white.opacity(0.8)).frame(width: 6, height: 6)
                Capsule().fill(.white.opacity(0.55)).frame(width: 22, height: 4)
                Capsule().fill(.white.opacity(0.4)).frame(width: 16, height: 4)
                Spacer()
            }.padding(.horizontal, 10).frame(height: 14).background(.black.opacity(0.28))
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    ForEach([0xFF5F57, 0xFEBC2E, 0x28C840], id: \.self) { Circle().fill(Color(hex: $0)).frame(width: 7, height: 7) }
                }.padding(.bottom, 2)
                bar(0.70, Color(red: 40/255, green: 30/255, blue: 80/255).opacity(0.25))
                bar(0.85, Color(red: 40/255, green: 30/255, blue: 80/255).opacity(0.18))
                bar(0.50, Color(red: 40/255, green: 30/255, blue: 80/255).opacity(0.18))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.top, 8)
            .frame(width: 150, height: 96)
            .background(.white.opacity(0.88), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .shadow(color: Color(red: 30/255, green: 10/255, blue: 60/255).opacity(0.35), radius: 12, y: 10)
            .offset(x: 26, y: 34)
            VStack(alignment: .leading, spacing: 8) {
                bar(0.60, .white.opacity(0.4), height: 5)
                bar(0.80, Color(red: 120/255, green: 200/255, blue: 1).opacity(0.7), height: 5)
                bar(0.45, .white.opacity(0.3), height: 5)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.top, 14)
            .frame(width: 110, height: 78)
            .background(Color(red: 20/255, green: 16/255, blue: 40/255).opacity(0.78), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .shadow(color: Color(red: 30/255, green: 10/255, blue: 60/255).opacity(0.35), radius: 12, y: 10)
            .frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 22).offset(y: 52)
            HStack(spacing: 6) {
                ForEach([0x4AA8FF, 0xFFD24A, 0x5FD37A, 0xFF7A6B, 0xC9C9D6], id: \.self) {
                    RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color(hex: $0)).frame(width: 18, height: 18)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.white.opacity(0.28), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.3), lineWidth: 1))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).padding(.bottom, 8)
        }
    }
    private func bar(_ fraction: CGFloat, _ color: Color, height: CGFloat = 6) -> some View {
        GeometryReader { geo in Capsule().fill(color).frame(width: geo.size.width * fraction, height: height) }
            .frame(height: height)
    }
}

extension Color {
    init(hex: Int) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

enum MacAvailability {
    case checking, available, unreachable, pairingRequired
    var color: Color { self == .available ? .green : self == .unreachable ? .red : .secondary }
    var label: String {
        switch self {
        case .checking: "Checking…"
        case .available: "Online"
        case .unreachable: "Unreachable"
        case .pairingRequired: "Pairing Required"
        }
    }
}
