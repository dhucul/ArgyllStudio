import SwiftUI

enum Palette {
    static let background = Color(red: 0.065, green: 0.073, blue: 0.085)
    static let sidebar = Color(red: 0.085, green: 0.094, blue: 0.108)
    static let card = Color(red: 0.104, green: 0.116, blue: 0.132)
    static let inset = Color(red: 0.075, green: 0.085, blue: 0.1)
    static let line = Color.white.opacity(0.075)
    static let secondary = Color(red: 0.57, green: 0.61, blue: 0.67)
    static let accent = Color(red: 0.94, green: 0.67, blue: 0.37)
    static let green = Color(red: 0.46, green: 0.77, blue: 0.65)
}

struct Panel<Content: View>: View {
    var title: String
    var subtitle: String = ""
    var icon: String = ""
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !title.isEmpty {
                HStack {
                    if !icon.isEmpty { Image(systemName: icon).foregroundStyle(Palette.accent) }
                    Text(title).font(.system(size: 14, weight: .semibold))
                    Spacer()
                    if !subtitle.isEmpty { Text(subtitle).font(.system(size: 11)).foregroundStyle(Palette.secondary) }
                }
            }
            content
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Palette.line, lineWidth: 1))
    }
}

struct Eyebrow: View {
    var text: String
    var body: some View { Text(text.uppercased()).font(.system(size: 10, weight: .semibold, design: .monospaced)).tracking(1.6).foregroundStyle(Palette.secondary) }
}

struct FormField<Content: View>: View {
    var label: String
    var hint: String = ""
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(Color.white.opacity(0.8))
            content.labelsHidden().controlSize(.large)
            if !hint.isEmpty { Text(hint).font(.system(size: 10)).foregroundStyle(Palette.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PrimaryButton: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color.black.opacity(0.85))
            .padding(.horizontal, 19).padding(.vertical, 12)
            .background(Palette.accent.opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.3), in: RoundedRectangle(cornerRadius: 8))
            .opacity(enabled ? 1 : 0.65)
    }
}

struct SmallButton: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color.white.opacity(configuration.isPressed ? 0.12 : 0.055), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Palette.line))
            .opacity(enabled ? 1 : 0.4)
    }
}

struct MonitorArt: View {
    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(Color(red: 0.03, green: 0.035, blue: 0.04))
                RoundedRectangle(cornerRadius: 8)
                    .fill(LinearGradient(colors: [Color(red: 0.37, green: 0.53, blue: 0.59), Color(red: 0.73, green: 0.68, blue: 0.54), Color(red: 0.66, green: 0.40, blue: 0.36)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .padding(7)
                Circle().fill(Color.white.opacity(0.24)).frame(width: 63, height: 63).blur(radius: 16).offset(x: -20, y: -12)
                VStack(spacing: 0) {
                    Spacer()
                    HStack(spacing: 0) {
                        ForEach(0..<12) { index in Rectangle().fill(Color(white: Double(index) / 11)).frame(height: 12) }
                    }.padding(14)
                }
            }.frame(width: 200, height: 130).overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.16)))
            Rectangle().fill(LinearGradient(colors: [Color.white.opacity(0.17), Color.white.opacity(0.05)], startPoint: .top, endPoint: .bottom)).frame(width: 32, height: 18)
            RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.16)).frame(width: 76, height: 4)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 12)
        .accessibilityLabel("Monitor illustration")
    }
}

struct Metric: View {
    var label: String
    var value: String
    var unit: String
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Eyebrow(text: label)
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(value).font(.system(size: 34, weight: .light, design: .rounded)).monospacedDigit()
                Text(unit).font(.system(size: 12)).foregroundStyle(Palette.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct Hint: View {
    var icon: String = "info.circle"
    var text: String
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(Palette.accent)
            Text(text).font(.system(size: 12)).foregroundStyle(Palette.secondary).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
        }
    }
}
