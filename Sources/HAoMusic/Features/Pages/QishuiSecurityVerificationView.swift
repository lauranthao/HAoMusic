// Hosts the official Qishui verification component. The native chrome reuses
// the login sheet's title style and spacing; the verification UI itself
// belongs to Qishui.
//
// Reference: Coda (Wow-CaiCai/Coda, AGPL-3.0),
// Features/Pages/QishuiSecurityVerificationView.swift. iOS only.
import SwiftUI
import WebKit

struct QishuiSecurityVerificationView: View {
    let webView: WKWebView
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text("汽水音乐安全验证")
                .font(.title3.weight(.semibold))
            QishuiVerificationBrowser(webView: webView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Button("取消验证", action: onCancel)
                .buttonStyle(.plain)
        }
        .padding(Theme.Layout.contentInset)
    }
}

private struct QishuiVerificationBrowser: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
