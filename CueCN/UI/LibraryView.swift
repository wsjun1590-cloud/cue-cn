import SwiftUI

private struct ActivePromptTarget: Identifiable {
    let id = UUID()
    let script: Script
    var useBuiltInCamera: Bool
}

struct LibraryView: View {
    @Environment(ScriptStore.self) private var store
    @Bindable private var settings = PrompterSettings.shared
    @State private var path: [UUID] = []
    @State private var activeTarget: ActivePromptTarget?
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
                                openPrompter(script, builtInCamera: settings.preferBuiltInCamera)
                            } label: {
                                Image(systemName: settings.preferBuiltInCamera ? "video.fill" : "play.fill")
                                    .font(.system(size: 16, weight: .bold))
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
                            openPrompter(script, builtInCamera: true)
                        } label: {
                            Label("内置 4K 相机拍摄（可自由拖动）", systemImage: "video.fill")
                        }
                        Button {
                            openPrompter(script, builtInCamera: false)
                        } label: {
                            Label("画中画悬浮（配苹果原相机）", systemImage: "pip.enter")
                        }
                        Divider()
                        Button {
                            renamingID = script.id
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                    }
                    .swipeActions(edge: .leading) {
                        Button {
                            openPrompter(script, builtInCamera: true)
                        } label: {
                            Label("4K直拍", systemImage: "video.fill")
                        }
                        .tint(.cueAccent)

                        Button {
                            openPrompter(script, builtInCamera: false)
                        } label: {
                            Label("画中画", systemImage: "pip.enter")
                        }
                        .tint(.blue)
                    }
                }
                .onDelete { offsets in
                    let current = store.sorted
                    let ids = offsets.compactMap { current.indices.contains($0) ? current[$0].id : nil }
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
                        Text("点击下方「粘贴」或「新建」开始录制。")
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
                            let s = store.create(body: text)
                            openPrompter(s, builtInCamera: settings.preferBuiltInCamera)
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
                    openPrompter(script, builtInCamera: settings.preferBuiltInCamera)
                }
            }
        }
        .fullScreenCover(item: $activeTarget) { target in
            PrompterHostView(script: target.script, initialBuiltInCamera: target.useBuiltInCamera) {
                activeTarget = nil
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        .sheet(isPresented: $showLanSync) {
            LanSyncView { imported in
                showLanSync = false
                openPrompter(imported, builtInCamera: settings.preferBuiltInCamera)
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
            if CommandLine.arguments.contains("-demoPrompter"), activeTarget == nil, let first = store.sorted.first {
                openPrompter(first, builtInCamera: false)
            }
        }
        #endif
    }

    private func openPrompter(_ script: Script, builtInCamera: Bool) {
        activeTarget = ActivePromptTarget(script: script, useBuiltInCamera: builtInCamera)
    }
}

private struct PrompterHostView: View {
    let script: Script
    let onDismissAll: () -> Void
    @State private var useBuiltInCamera: Bool

    init(script: Script, initialBuiltInCamera: Bool, onDismissAll: @escaping () -> Void) {
        self.script = script
        self.onDismissAll = onDismissAll
        _useBuiltInCamera = State(initialValue: initialBuiltInCamera)
    }

    var body: some View {
        ZStack {
            if useBuiltInCamera {
                CameraPrompterView(
                    script: script,
                    onSwitchToPiP: { useBuiltInCamera = false },
                    onCloseAll: onDismissAll
                )
                .id("camera-\(script.id)")
            } else {
                PrompterView(
                    script: script,
                    onSwitchToBuiltInCamera: { useBuiltInCamera = true }
                )
                .id("pip-\(script.id)")
            }
        }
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
