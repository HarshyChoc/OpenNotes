import SwiftUI

struct MacRecipe: Identifiable, Codable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case single = "Single meeting", across = "Across meetings"
    }
    enum Group: String, Codable, CaseIterable {
        case featured = "Featured", before = "Before meetings", during = "During meetings", after = "After meetings"
    }
    var id = UUID()
    var name: String
    var prompt: String
    var symbol: String
    var kind: Kind
    var group: Group
    var folderID: UUID?
    var preview: String?

    static let catalog: [MacRecipe] = [
        .init(name: "List recent todos", prompt: "List my recent todos. Group them by meeting and include the owner and due date when mentioned.", symbol: "checklist", kind: .across, group: .featured, preview: "See tasks by meeting, owner and due date."),
        .init(name: "Write follow up email", prompt: "Draft a concise follow-up email for this meeting. Include decisions and next steps, with names and dates where agreed.", symbol: "envelope", kind: .single, group: .featured, preview: "Turn decisions and next steps into an email."),
        .init(name: "Weekly review", prompt: "Write a weekly update covering progress, open decisions and blockers from my most recent meetings. Link each point to its source.", symbol: "calendar", kind: .across, group: .featured, preview: "Recap progress, blockers and open questions."),
        .init(name: "Prepare for my next call", prompt: "Use past conversations to prepare a short agenda. Flag unresolved questions, commitments and topics worth revisiting.", symbol: "list.bullet.clipboard", kind: .across, group: .before, preview: "Build an agenda from previous conversations."),
        .init(name: "Catch me up", prompt: "Summarize where this conversation left off and what I should review before we meet again.", symbol: "clock.arrow.circlepath", kind: .single, group: .before, preview: "Review where the conversation left off."),
        .init(name: "Questions to ask", prompt: "Which questions in this meeting still need answers? Suggest an exact follow-up question for each.", symbol: "questionmark.bubble", kind: .single, group: .during, preview: "Find questions that still need an answer."),
        .init(name: "Compare perspectives", prompt: "Compare viewpoints across these meetings. Where do people agree or disagree? Distinguish direct statements from inferences.", symbol: "person.2", kind: .across, group: .during, preview: "See where people agree and disagree."),
        .init(name: "List action items", prompt: "Extract action items, owners, deadlines and dependencies. Mark anything that was left unspecified.", symbol: "checkmark.circle", kind: .single, group: .after, preview: "Identify tasks, owners and deadlines."),
        .init(name: "Track decisions", prompt: "Trace decisions across these meetings. Identify what changed and which choices remain open.", symbol: "arrow.triangle.branch", kind: .across, group: .after, preview: "Trace decisions and see what changed."),
        .init(name: "Summarize this meeting", prompt: "Give me the key takeaways from this meeting in five short bullet points, with supporting quotes.", symbol: "text.alignleft", kind: .single, group: .after, preview: "Get five key points with supporting quotes.")
    ]

    static func suggestions(scope: ChatScope, selection: Set<UUID> = []) -> [MacRecipe] {
        let kind: Kind
        if case .meeting = scope { kind = .single }
        else { kind = selection.count == 1 ? .single : .across }
        return catalog.filter { $0.kind == kind }
    }
}

struct MacRecipesView: View {
    @EnvironmentObject private var store: NotesStore
    @EnvironmentObject private var nav: MacNavigation
    private enum Tab: String, CaseIterable { case discover = "Discover", mine = "My recipes", workspace = "Workspace" }
    @State private var tab = Tab.discover
    @State private var query = ""
    @State private var kind: MacRecipe.Kind?
    @State private var custom: [MacRecipe] = []
    @State private var editing: MacRecipe?
    @State private var choosing: MacRecipe?
    @State private var deleting: MacRecipe?
    @State private var issue: String?
    @State private var readFailed = false

    private var file: URL { store.notebookDirectory.appendingPathComponent("recipes.json") }
    private var filtered: [MacRecipe] {
        let recipes = tab == .discover ? MacRecipe.catalog : custom.filter { tab == .mine || $0.folderID != nil }
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return recipes.filter {
            (kind == nil || $0.kind == kind) &&
            (search.isEmpty || $0.name.localizedStandardContains(search) || $0.prompt.localizedStandardContains(search)
                || $0.preview?.localizedStandardContains(search) == true)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 23) {
                HStack {
                    Text("Recipes").font(.system(size: 32, design: .serif))
                    Spacer()
                    Button("New recipe", systemImage: "plus") {
                        editing = MacRecipe(name: "", prompt: "", symbol: "sparkle", kind: kind ?? .across, group: .featured)
                    }.disabled(readFailed).controlSize(.large).accessibilityIdentifier("recipe.create")
                }
                HStack(spacing: 18) {
                    ForEach(Tab.allCases, id: \.self) { item in
                        Button(item.rawValue) { tab = item }
                            .buttonStyle(.plain).foregroundStyle(item == tab ? .primary : .secondary)
                            .font(.system(size: 14, weight: item == tab ? .semibold : .regular))
                            .padding(.bottom, 10).overlay(alignment: .bottom) {
                                if item == tab { Capsule().frame(height: 2) }
                            }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).overlay(alignment: .bottom) { Divider() }
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search recipes", text: $query).textFieldStyle(.plain)
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).help("Clear search")
                    }
                    Picker("Meeting scope", selection: $kind) {
                        Text("All recipes").tag(nil as MacRecipe.Kind?)
                        ForEach(MacRecipe.Kind.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                    }.labelsHidden().fixedSize()
                }.padding(10).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
                if tab == .workspace {
                    Text("These recipes open in a specific folder. They’re saved on this Mac and visible only to you.")
                        .foregroundStyle(.secondary)
                }
                if let issue { Text(issue).foregroundStyle(.orange).textSelection(.enabled) }
                if filtered.isEmpty && !readFailed {
                    let searching = !query.isEmpty || kind != nil
                    ContentUnavailableView(searching ? "No matching recipes" : "No recipes yet", systemImage: "book.closed",
                        description: Text(searching ? "Try another search or meeting scope." :
                            tab == .workspace ? "Create a recipe for a folder to see it here." : "Save a prompt you use often as a recipe."))
                }
                ForEach(MacRecipe.Group.allCases, id: \.self) { group in
                    let entries = filtered.filter { $0.group == group }
                    if !entries.isEmpty {
                        VStack(alignment: .leading, spacing: 13) {
                            Text(tab == .discover ? group.rawValue : "Saved recipes").font(.system(size: 19, design: .serif))
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 222), spacing: 12)], spacing: 12) {
                                ForEach(entries) { recipe in card(recipe) }
                            }
                        }
                    }
                }
            }.padding(.horizontal, 36).padding(.top, 28).padding(.bottom, 60)
                .frame(maxWidth: 936).frame(maxWidth: .infinity)
        }
        .task(id: file) { load() }
        .sheet(item: $editing) { recipe in
            MacRecipeEditor(recipe: recipe, folders: store.folders) { newValue in
                var updated = custom
                if let index = custom.firstIndex(where: { $0.id == newValue.id }) { updated[index] = newValue }
                else { updated.insert(newValue, at: 0) }
                try save(updated)
                tab = .mine; query = ""; kind = nil
            }
        }
        .sheet(item: $choosing) { recipe in
            MacSourcePicker(title: recipe.name, single: true, selected: []) { ids in
                if let id = ids.first { nav.beginChat(scope: .meeting(id), prompt: recipe.prompt) }
            }
        }
        .alert("Delete this recipe?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { value in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                do { try save(custom.filter { $0.id != value.id }) }
                catch { issue = error.localizedDescription }
            }
        } message: { Text("“\($0.name)” will be removed from this Mac. Existing chats will stay in history.") }
    }

    private func card(_ recipe: MacRecipe) -> some View {
        Button {
            if recipe.kind == .single { choosing = recipe }
            else if let folderID = recipe.folderID {
                guard store.folders.contains(where: { $0.id == folderID }) else {
                    issue = "The linked folder is missing. Edit the recipe to choose another folder."; return
                }
                nav.beginChat(scope: .folder(folderID), prompt: recipe.prompt)
            } else { nav.beginChat(scope: .all, prompt: recipe.prompt) }
        } label: {
            VStack(alignment: .leading, spacing: 9) {
                Image(systemName: recipe.symbol).font(.system(size: 18)).foregroundStyle(.secondary)
                Text(recipe.name).font(.system(size: 14, weight: .medium)).lineLimit(1)
                Text(recipe.preview ?? recipe.prompt).foregroundStyle(.secondary).lineLimit(2, reservesSpace: true)
                    .font(.system(size: 12)).multilineTextAlignment(.leading)
                Text(recipe.folderID.map { id in store.folders.first(where: { $0.id == id })?.name ?? "Missing folder" }
                     ?? recipe.kind.rawValue).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(16).contentShape(Rectangle())
        }.buttonStyle(MacRecipeStyle()).help(recipe.prompt)
            .overlay(alignment: .topTrailing) {
                Menu {
                    if tab != .discover {
                        Button("Edit recipe") { editing = recipe }
                        Button("Delete recipe", role: .destructive) { deleting = recipe }
                    } else {
                        Button("Customize recipe") {
                            var copy = recipe
                            copy.id = UUID()
                            copy.group = .featured
                            copy.preview = nil
                            editing = copy
                        }.disabled(readFailed)
                    }
                    Button("Copy prompt") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(recipe.prompt, forType: .string) }
                } label: { Image(systemName: "ellipsis").frame(width: 24, height: 20) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().padding(9).help("Recipe options")
            }
    }

    private func load() {
        custom = []; issue = nil; readFailed = false
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do { custom = try JSONDecoder().decode([MacRecipe].self, from: Data(contentsOf: file)) }
        catch { readFailed = true; issue = "Saved recipes couldn’t be opened. The original file is unchanged. \(error.localizedDescription)" }
    }

    private func save(_ items: [MacRecipe]) throws {
        guard !readFailed else { throw NotebookError.message("Couldn’t open saved recipes.") }
        try JSONEncoder().encode(items).write(to: file, options: .atomic)
        custom = items; issue = nil
    }
}

private struct MacRecipeStyle: ButtonStyle {
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(.primary.opacity(configuration.isPressed ? 0.12 : (hover ? 0.08 : 0.045)),
                                       in: RoundedRectangle(cornerRadius: 13))
            .overlay { RoundedRectangle(cornerRadius: 13).stroke(.primary.opacity(0.085)) }
            .onHover { hover = $0 }
    }
}

private struct MacRecipeEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var recipe: MacRecipe
    let folders: [Folder]
    let save: (MacRecipe) throws -> Void
    @State private var errorText: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Recipe").font(.system(size: 24, design: .serif))
            TextField("Recipe name", text: $recipe.name).controlSize(.large)
            Picker("Use with", selection: $recipe.kind) {
                ForEach(MacRecipe.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            if recipe.kind == .across {
                Picker("Folder", selection: $recipe.folderID) {
                    Text("All notes").tag(nil as UUID?)
                    ForEach(folders) { Text($0.name).tag(Optional($0.id)) }
                    if let id = recipe.folderID, !folders.contains(where: { $0.id == id }) {
                        Text("Missing folder").tag(Optional(id))
                    }
                }
            }
            Text("What should Luna do?").fontWeight(.medium)
            TextEditor(text: $recipe.prompt).font(.body).scrollContentBackground(.hidden)
                .padding(9).frame(height: 140).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel("Recipe prompt")
            Text("Saved in this notebook on this Mac. You can edit the prompt before sending.").font(.caption).foregroundStyle(.secondary)
            if let errorText { Text(errorText).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save recipe") {
                    var item = recipe
                    item.name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    item.prompt = item.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                    if item.kind == .single { item.folderID = nil }
                    if let id = item.folderID, !folders.contains(where: { $0.id == id }) {
                        errorText = "Choose an existing folder."; return
                    }
                    guard !item.name.isEmpty, !item.prompt.isEmpty, item.name.count <= 120, item.prompt.unicodeScalars.count <= 8000 else {
                        errorText = "Enter a name up to 120 characters and a prompt up to 8,000 characters."; return
                    }
                    do { try save(item); dismiss() } catch { errorText = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 480)
    }
}
