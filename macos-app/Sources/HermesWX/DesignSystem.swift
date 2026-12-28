import SwiftUI

enum AppPalette {
    static let canvas = Color(red: 0.961, green: 0.969, blue: 0.984)       // #F5F7FB
    static let card = Color.white
    static let subtleFill = Color(red: 0.945, green: 0.957, blue: 0.976)   // #F1F4F9
    static let border = Color.black.opacity(0.07)
    static let ink = Color(red: 0.06, green: 0.09, blue: 0.16)             // #0F172A
    static let muted = Color(red: 0.39, green: 0.45, blue: 0.55)           // #64748B
}

struct SurfaceCard<Content: View>: View {
    var padding: CGFloat = 16
    var cornerRadius: CGFloat = 12
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(AppPalette.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(AppPalette.border, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.03), radius: 6, x: 0, y: 2)
    }
}

struct PageHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(AppPalette.ink)
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(AppPalette.muted)
        }
    }
}

struct IconBadge: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 34
    var iconSize: CGFloat = 15

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: iconSize, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(color.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
    }
}

struct StatusPill: View {
    let text: String
    let color: Color
    var showDot: Bool = true

    var body: some View {
        HStack(spacing: 6) {
            if showDot {
                Circle()
                    .fill(color)
                    .frame(width: 7, height: 7)
            }
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.11))
        .clipShape(Capsule())
    }
}

struct SectionHeader: View {
    let title: String
    var subtitle: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(AppPalette.ink)
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(AppPalette.muted)
            }
            Spacer()
        }
    }
}

struct ServiceGridCard<Trailing: View>: View {
    let title: String
    let subtitle: String
    let metric: String
    let icon: String
    let accent: Color
    let statusText: String
    let statusColor: Color
    @ViewBuilder var trailing: Trailing

    var body: some View {
        SurfaceCard(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    IconBadge(symbol: icon, color: accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(AppPalette.ink)
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(AppPalette.muted)
                            .lineLimit(1)
                    }
                    Spacer()
                    StatusPill(text: statusText, color: statusColor)
                }

                Divider()
                    .opacity(0.5)

                HStack {
                    Text(metric)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(AppPalette.muted)
                        .lineLimit(1)
                    Spacer()
                    trailing
                }
            }
        }
    }
}

extension ServiceGridCard where Trailing == EmptyView {
    init(
        title: String,
        subtitle: String,
        metric: String,
        icon: String,
        accent: Color,
        statusText: String,
        statusColor: Color
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            metric: metric,
            icon: icon,
            accent: accent,
            statusText: statusText,
            statusColor: statusColor
        ) {
            EmptyView()
        }
    }
}
