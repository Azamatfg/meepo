import SwiftUI

struct NewSessionSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var projectId: Int64?
    @State private var model = ""
    @State private var name = ""
    /// Other projects this session also works in (`claude --add-dir`).
    @State private var alsoIn: Set<String> = []
    @State private var effort = ""
    @State private var size = Stage.Size.feature
    /// Worktrees need git; a plain folder project runs sessions in the folder itself. Read off the main
    /// thread when the project changes — never from `body` (running git there crashed, 2026-09-25).
    @State private var isGit = false
    @State private var prompt = ""
    @State private var error: String?
    @State private var useWorktree = false
    @State private var featureName = ""
    /// Past conversations in the project's folder, newest first; the ones open in Meepo left out.
    @State private var past: [ClaudeImport.ClaudeSession] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("NEW SESSION").font(Fonts.title(18)).foregroundStyle(Tokens.text)
            FieldRow("Project") {
                PixelMenu(selection: store.projects.first { $0.id == projectId }?.name ?? "—") {
                    // The workspace shown first; the rest stay reachable.
                    ForEach(store.workspaceProjects + store.projects.filter { p in !store.workspaceProjects.contains { $0.id == p.id } }) { project in
                        Button(project.name) { projectId = project.id }
                    }
                }
            }
            FieldRow("Worktree") {
                Button(useWorktree ? "ON" : "OFF") { useWorktree.toggle() }
                    .buttonStyle(PixelButtonStyle())
                    .disabled(!isGit)
                    .overlay { if useWorktree { Rectangle().stroke(Tokens.selection, lineWidth: 2) } }
                    .help("Separate git worktree and branch (claude -w), so parallel features don't touch each other's files")
            }
            if useWorktree {
                TextField("Feature name, e.g. login-google", text: $featureName)
                    .textFieldStyle(.plain)
                    .font(Fonts.mono(13))
                    .foregroundStyle(Tokens.text)
                    .padding(6)
                    .background(Tokens.terminalBg)
                    .sunken()
            }
            FieldRow("Name") {
                TextField("optional — e.g. refunds, bugfix login", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 260)
                    .help("Tells this session apart from others in the same project; Claude Code shows it too")
            }
            if store.projects.count > 1 {
                FieldRow("Also work in") {
                    Menu {
                        // The whole workspace of the project picked, as "New Session for All of" does.
                        let picked = store.projects.first { $0.id == projectId }
                        if let workspace = picked?.workspace {
                            let members = store.projects.filter { $0.workspace == workspace && $0.id != projectId }.map(\.path)
                            if !members.isEmpty {
                                Button("All of \(workspace)") { alsoIn = Set(members) }
                                Divider()
                            }
                        } else if let picked, let id = picked.id, !store.workspaceNames.isEmpty {
                            // In no workspace: put it in one, and "All of" it shows here.
                            Menu("Put \(picked.name) in a Workspace") {
                                ForEach(store.workspaceNames, id: \.self) { name in Button(name) { store.setWorkspace(id, to: name) } }
                            }
                            Divider()
                        }
                        ForEach(store.projects.filter { $0.id != projectId }) { other in
                            Toggle(other.name, isOn: Binding(
                                get: { alsoIn.contains(other.path) },
                                set: { if $0 { alsoIn.insert(other.path) } else { alsoIn.remove(other.path) } }))
                        }
                    } label: {
                        Text(alsoIn.isEmpty ? "Only this project"
                             : store.projects.filter { alsoIn.contains($0.path) }.map(\.name).joined(separator: ", "))
                    }
                    .fixedSize()
                    .help("The session can read and change these projects too (claude --add-dir), and shows their Source Control and CI")
                }
            }
            FieldRow("Model") {
                PixelMenu(selection: store.modelChoices().first { $0.value == model }?.title ?? model) {
                    ForEach(store.modelChoices(), id: \.value) { option in
                        Button(option.title) { model = option.value }
                    }
                }
            }
            FieldRow("Effort") {
                PixelMenu(selection: effort.isEmpty ? "Default" : effort) {
                    ForEach(ClaudeLauncher.effortLevels, id: \.self) { level in
                        Button(level.isEmpty ? "Default" : level) { effort = level }
                    }
                }
                .help("How hard Claude thinks. ultracode also lets it run multi-agent workflows — slower and uses more of your limit")
            }
            if specCommand != nil {
                FieldRow("Size") {
                    PixelMenu(selection: size.rawValue) {
                        ForEach(Stage.Size.allCases, id: \.self) { option in
                            Button(option.rawValue) { size = option }.help(option.help)
                        }
                    }
                    .help(size.help)
                }
            }
            Text("First prompt (optional)").font(.caption).foregroundStyle(Tokens.textDim)
            TextEditor(text: $prompt)
                .font(Fonts.mono(13))
                .foregroundStyle(Tokens.text)
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: 110)
                .background(Tokens.terminalBg)
                .sunken()
            if !past.isEmpty {
                Text("OR CONTINUE A PAST CONVERSATION").font(.caption).foregroundStyle(Tokens.textDim)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(past, id: \.id) { conversation in
                            Button { resume(conversation) } label: {
                                HStack {
                                    Text(conversation.title).foregroundStyle(Tokens.text).lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text(conversation.date.formatted(.relative(presentation: .named)))
                                        .font(.caption).foregroundStyle(Tokens.textDim)
                                }
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("claude --resume \(conversation.id)")
                        }
                    }
                }
                .frame(height: min(CGFloat(past.count) * 24 + 8, 150))
                .background(Tokens.terminalBg)
                .sunken()
            }
            if let error {
                Text(error).foregroundStyle(Tokens.danger)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Start") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(projectId == nil || (useWorktree && ClaudeLauncher.worktreeSlug(featureName).isEmpty))
            }
            .buttonStyle(PixelButtonStyle())
        }
        .padding(16)
        .frame(width: 460)
        .background(Tokens.grass)
        .pixelFrame(6)
        .onAppear { projectId = store.newSessionProjectId }
        .task(id: projectId) {
            guard let path = store.projects.first(where: { $0.id == projectId })?.path else {
                past = []
                isGit = false
                useWorktree = false
                return
            }
            isGit = await Task.detached { GitService.output(["rev-parse", "--is-inside-work-tree"], in: path) == "true" }.value
            // SPEC module 5: a second session in the same project defaults to its own worktree.
            useWorktree = isGit && store.sessions.contains { $0.projectId == projectId && $0.sshHost == nil }
            let open = Set(store.sessions.map(\.claudeSessionId))
            past = await Task.detached { ClaudeImport.claudeSessions(for: path) }.value.filter { !open.contains($0.id) }
        }
    }

    /// Opens the conversation in Meepo where it stopped (claude --resume), in the project folder.
    private func resume(_ conversation: ClaudeImport.ClaudeSession) {
        guard let projectId else { return }
        do {
            try store.createSession(projectId: projectId, model: nil, prompt: nil, resuming: conversation.id)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// What runs the spec interview in this project (`meepo:spec`, or the project's own /spec); nil hides Size.
    private var specCommand: String? {
        guard let projectId, let spec = store.stages.first(where: { $0.name == "spec" }) else { return nil }
        return store.command(for: spec, in: projectId)
    }

    private func create() {
        guard let projectId else { return }
        do {
            try store.createSession(projectId: projectId, model: model.isEmpty ? nil : model,
                                    prompt: Stage.firstPrompt(prompt.trimmingCharacters(in: .whitespacesAndNewlines),
                                                              size: size, spec: specCommand),
                                    effort: effort.isEmpty ? nil : effort,
                                    worktree: useWorktree ? featureName : nil, name: name,
                                    extraDirs: store.projects.filter { alsoIn.contains($0.path) && $0.id != projectId }.map(\.path))
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Label on the left, control on the right.
struct FieldRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    init(_ label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        HStack {
            Text(label).foregroundStyle(Tokens.text)
            Spacer()
            content
        }
    }
}

/// Drop-down in the pixel button look instead of the system pop-up.
struct PixelMenu<Items: View>: View {
    let selection: String
    @ViewBuilder let items: Items

    var body: some View {
        Menu {
            items
        } label: {
            HStack(spacing: 6) {
                Text(selection)
                Text("▾")
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(PixelButtonStyle())
        .fixedSize()
    }
}
