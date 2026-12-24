import SwiftUI

struct LibraryView: View {
    @Environment(ScriptStore.self) private var store
    @State private var path: [UUID] = []
    @State private var prompting: Script?
    @State private var showSettings = false
    @State private var showLanSync = false
    @State private var renamingID: UUID?

    var body: some View {
        NavigationStack(path: $path) {
            List {
                ForEach(store.sorted) { script in
                    NavigationLink(value: script.id) {
                        HStack(spacing: 12) {
                            ScriptRow(script: script)
                            Spacer(minLength: 0)
                            Button {
                                prompting = script
                            } label: {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 17, weight: .bold))
                                    .foregroundStyle(.black)
                                    .frame(width: 44, height: 44)
                                    .background(Color.cueAccent, in: Circle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("开始提词")
                        }
                    }
                    .contextMenu {
                        Button {
                            renamingID = script.id
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                    }
                    .swipeActions(edge: .leading) {
                        Button {
                            prompting = script
                        } label: {
                            Label("开拍", systemImage: "play.fill")
                        }
                        .tint(.cueAccent)
                    }
                }
                .onDelete { offsets in
                    let ids = offsets.map { store.sorted[$0].id }
                    store.delete(ids)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("灵动提词")
            .overlay {
                if store.scripts.isEmpty {
                    ContentUnavailableView {
                        Label("还没有口播文稿", systemImage: "text.alignleft")
                    } description: {
                        Text("点击下方「粘贴开拍」或「新建」开始录制。")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 10) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 48, height: 48)
                            .background(.regularMaterial, in: Circle())
                    }
                    .accessibilityLabel("设置")

                    Button {
                        showLanSync = true
                    } label: {
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 48, height: 48)
                            .background(.regularMaterial, in: Circle())
                    }
                    .accessibilityLabel("电脑局域网同步")

                    Spacer()

                    Button {
                        path.append(store.create().id)
                    } label: {
                        Label("新建", systemImage: "square.and.pencil")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 16)
                            .frame(height: 48)
                            .background(.regularMaterial, in: Capsule())
                    }

                    PasteButton(payloadType: String.self) { strings in
                        let text = strings.joined(separator: "\n\n")
                        Task { @MainActor in
                            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                            prompting = store.create(body: text)
                        }
                    }
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .labelStyle(.titleAndIcon)
                    .tint(.cueAccent)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
            .navigationDestination(for: UUID.self) { id in
                ScriptEditorView(scriptID: id) { script in
                    prompting = script
                }
            }
        }
        .fullScreenCover(item: $prompting) { script in
            PrompterView(script: script)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        .sheet(isPresented: $showLanSync) {
            LanSyncView { imported in
                showLanSync = false
                prompting = imported
            }
        }
        .renameAlert(isPresented: Binding(get: { renamingID != nil }, set: { if !$0 { renamingID = nil } }),
                     current: renamingID.flatMap { store.script($0)?.title } ?? "") { title in
            if let id = renamingID, var s = store.script(id) {
                s.title = title
                store.update(s)
            }
        }
        #if DEBUG
        .onAppear {
            if CommandLine.arguments.contains("-demoPrompter"), prompting == nil {
                prompting = store.sorted.first
            }
        }
        #endif
    }
}

private struct ScriptRow: View {
    let script: Script

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(script.displayTitle)
                .font(.headline)
                .lineLimit(1)
            if !script.preview.isEmpty {
                Text(script.preview)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Text("\(script.countLabel) · \(script.durationText)")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }
}
