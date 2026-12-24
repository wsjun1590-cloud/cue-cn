import SwiftUI

extension View {
    func renameAlert(isPresented: Binding<Bool>, current: String, onRename: @escaping (String) -> Void) -> some View {
        modifier(RenameAlert(isPresented: isPresented, current: current, onRename: onRename))
    }
}

private struct RenameAlert: ViewModifier {
    @Binding var isPresented: Bool
    let current: String
    let onRename: (String) -> Void
    @State private var text = ""

    func body(content: Content) -> some View {
        content
            .alert("重命名文稿", isPresented: $isPresented) {
                TextField("标题", text: $text)
                Button("取消", role: .cancel) {}
                Button("确定", action: commit)
            }
            .onChange(of: isPresented) { _, shown in
                if shown { text = current }
            }
    }

    private func commit() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { onRename(t) }
    }
}
