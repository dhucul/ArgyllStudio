import SwiftUI
import WebKit

struct OptionsReferenceView: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Controls & command reference", systemImage: "questionmark.circle").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(SmallButton())
            }.padding(18).background(Palette.sidebar)
            if let url = Bundle.main.url(forResource: "ControlReference", withExtension: "html") {
                ReferenceWebView(url: url)
            } else {
                Text("The options reference is unavailable in this build. Complete tool help is available in Command lab.")
                    .foregroundStyle(Palette.secondary).padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.frame(width: 940, height: 680).background(Palette.background)
    }
}

private struct ReferenceWebView: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> WKWebView {
        let view = WKWebView()
        view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        return view
    }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
