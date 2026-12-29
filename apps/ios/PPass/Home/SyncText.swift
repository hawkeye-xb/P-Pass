import SwiftUI

/// 线上仍使用原生 Text；调试宿主通过显式注入观察已挂载的文本与按钮。
struct SyncText: View {
    let value: String
    init(_ value: String) { self.value = value }

    #if DEBUG
    @Environment(\.syncRenderProbe) private var probe
    @State private var token = UUID()
    #endif

    var body: some View {
        Text(verbatim: value)
            #if DEBUG
            .onAppear { probe?.texts[token] = value }
            .onChange(of: value) { probe?.texts[token] = $0 }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { probe?.frames[token] = $0 }
            .onDisappear { probe?.texts[token] = nil; probe?.frames[token] = nil }
            #endif
    }
}

extension View {
    @ViewBuilder func syncAction(_ id: String) -> some View {
        #if DEBUG
        modifier(SyncActionObserver(id: id))
        #else
        self
        #endif
    }
}

#if DEBUG
@MainActor final class SyncRenderProbe {
    var texts: [UUID: String] = [:]
    var frames: [UUID: CGRect] = [:]
    var actions: [String: () -> Void] = [:]
}

private enum SyncRenderKey: EnvironmentKey {
    static let defaultValue: SyncRenderProbe? = nil
}

extension EnvironmentValues {
    var syncRenderProbe: SyncRenderProbe? {
        get { self[SyncRenderKey.self] }
        set { self[SyncRenderKey.self] = newValue }
    }
}

private struct SyncActionObserver: ViewModifier {
    let id: String
    @Environment(\.syncRenderProbe) private var probe
    func body(content: Content) -> some View {
        if let probe {
            content.buttonStyle(ObservedAction(id: id, probe: probe))
        } else { content }
    }
}

private struct ObservedAction: PrimitiveButtonStyle {
    let id: String
    let probe: SyncRenderProbe
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onAppear { probe.actions[id] = { configuration.trigger() } }
            .onDisappear { probe.actions[id] = nil }
    }
}
#endif
