import AppKit
import SwiftUI
import UniformTypeIdentifiers
import DefaultAppCore

/// The everyday view of file associations. Content Types is the technical one.
struct FileTypesView: View {
    @ObservedObject var store: AppStore

    var body: some View {
        let sections = store.fileTypeSections
        if store.fileTypeIndex == nil {
            if store.snapshot != nil || store.isCatalogPending {
                ProgressView("Loading file types…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                EmptyStateView(title: "File types unavailable", message: "Refresh to reload the catalog.")
            }
        } else if sections.isEmpty {
            EmptyStateView(title: "No results", message: "Try a format name, an extension, or an application.",
                           symbol: "magnifyingglass")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(sections) { section in
                        Section {
                            ForEach(section.rows) { row in
                                FileTypeRowView(store: store, row: row)
                                    .modifier(GroupedRowBackground(isFirst: row.id == section.rows.first?.id,
                                                                   isLast: row.id == section.rows.last?.id))
                            }
                        } header: {
                            Text(section.category.title)
                                .font(.headline)
                                .padding(.top, 24)
                                .padding(.bottom, 8)
                                .accessibilityAddTraits(.isHeader)
                        }
                    }
                    Text("Changes apply across macOS.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.top, 16)
                }
                .frame(maxWidth: 780)
                .padding(.horizontal, 40)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }
}

/// Draws one slice of a rounded card, which keeps the rows of a card lazy.
private struct GroupedRowBackground: ViewModifier {
    let isFirst: Bool
    let isLast: Bool
    private let radius: CGFloat = 10

    func body(content: Content) -> some View {
        content
            .background {
                card.fill(Color(nsColor: .controlBackgroundColor)).modifier(edges)
            }
            .overlay {
                card.strokeBorder(Color(nsColor: .separatorColor).opacity(0.7)).modifier(edges)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .bottom) {
                if !isLast { Divider().padding(.leading, 56) }
            }
            .clipped()
    }

    private var card: RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }
    private var edges: CardEdges {
        CardEdges(top: isFirst ? 0 : -2 * radius, bottom: isLast ? 0 : -2 * radius)
    }

    private struct CardEdges: ViewModifier {
        let top: CGFloat
        let bottom: CGFloat
        func body(content: Content) -> some View {
            content.padding(.top, top).padding(.bottom, bottom)
        }
    }
}

private struct FileTypeRowView: View {
    private enum Applications: Equatable {
        case loading
        case loaded([ApplicationRecord])
        case failed
    }

    private struct LoadID: Hashable {
        let association: Association
        let revision: UInt
    }

    @ObservedObject var store: AppStore
    let row: FileTypeRow
    @State private var applications: Applications = .loading

    var body: some View {
        HStack(spacing: 12) {
            FileTypeIconView(association: row.association)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).lineLimit(1)
                Text(row.filenameExtensionLabel)
                    .font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail)
            }
            .help("\(row.name) (\(row.filenameExtensionLabel))")
            .accessibilityElement(children: .combine)
            Spacer(minLength: 24)
            status
            control
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .accessibilityElement(children: .contain)
        .task(id: LoadID(association: row.association, revision: store.catalogRevision)) {
            await loadApplications()
        }
    }

    @ViewBuilder
    private var status: some View {
        if store.pendingFileType == row.association {
            ProgressView().controlSize(.small)
            Text("Confirm in macOS if asked").font(.callout).foregroundStyle(.secondary)
        } else if store.changedFileType == row.association {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .help("Default application changed")
                .accessibilityLabel("Default application changed")
        }
    }

    @ViewBuilder
    private var control: some View {
        switch row.defaultHandler {
        case .notLoaded:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking…").foregroundStyle(.secondary)
            }
            .frame(width: 230, alignment: .trailing)
        case .failed(let message):
            HStack(spacing: 8) {
                Text("Unavailable").foregroundStyle(.secondary).help(message)
                Button("Try Again") { Task { await store.reloadFileTypeDefault(for: row.association) } }
            }
            .frame(width: 230, alignment: .trailing)
        case .application, .none:
            menu
        }
    }

    private var menu: some View {
        Menu {
            switch applications {
            case .loading: Text("Loading applications…")
            case .failed: Button("Reload Applications") { Task { await loadApplications() } }
            case .loaded: EmptyView()
            }
            ForEach(choices) { application in
                Toggle(isOn: Binding(get: { application.id == current?.id }, set: { _ in select(application) })) {
                    Label { Text(title(for: application)) } icon: {
                        Image(nsImage: AppIconView.menuIcon(for: application.url))
                    }
                    .labelStyle(.titleAndIcon)
                }
            }
            Divider()
            Button("Use DefaultApp as Default") {
                Task { await store.setFileTypeDefault(at: Bundle.main.bundleURL, for: row.association) }
            }
            .disabled(current?.id == ApplicationReference(url: Bundle.main.bundleURL).id)
            Button("Other Application…", action: chooseApplication)
            if row.isInCatalog {
                Button("Show in Content Types") { store.navigate(to: row.association) }
            }
        } label: {
            HStack(spacing: 7) {
                if let current { AppIconView(url: current.url, size: 16) }
                Text(current?.displayName ?? "Choose Application…").lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
            }
            .frame(width: 200, alignment: .leading)
        }
        .menuStyle(.borderedButton)
        .frame(width: 230)
        .disabled(store.pendingMutation != nil || store.isCreatingAssociation)
        .accessibilityLabel("\(row.name) opens with")
        .accessibilityValue(current?.displayName ?? "No default application")
    }

    private var current: ApplicationRecord? { row.defaultHandler.application }

    /// The current default may be an app that never registered for this type.
    private var choices: [ApplicationRecord] {
        guard case .loaded(let registered) = applications else { return current.map { [$0] } ?? [] }
        guard let current, !registered.contains(where: { $0.id == current.id }) else { return registered }
        return [current] + registered
    }

    /// Copies of one app need their location to be told apart.
    private func title(for application: ApplicationRecord) -> String {
        let hasTwin = choices.contains { $0.id != application.id && $0.displayName == application.displayName }
        return hasTwin
            ? "\(application.displayName) (\(application.url.deletingLastPathComponent().path))"
            : application.displayName
    }

    private func select(_ application: ApplicationRecord) {
        guard application.id != current?.id else { return }
        Task { await store.setFileTypeDefault(application.reference, for: row.association) }
    }

    private func loadApplications() async {
        do {
            applications = .loaded(try await store.fileTypeApplications(for: row.association))
        } catch is CancellationError {
            return
        } catch {
            applications = .failed
        }
    }

    private func chooseApplication() {
        let panel = NSOpenPanel()
        panel.title = "Choose Default Application"
        panel.message = "Select the application that opens \(row.name) files (\(row.filenameExtensionLabel))."
        panel.prompt = "Set Default"
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await store.setFileTypeDefault(at: url, for: row.association) }
    }
}

private struct FileTypeIconView: View {
    let association: Association
    @State private var icon: NSImage?

    var body: some View {
        Group {
            if let icon {
                Image(nsImage: icon).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
            } else {
                Color.clear
            }
        }
        .frame(width: 28, height: 28)
        .accessibilityHidden(true)
        .task(id: association) {
            icon = NSWorkspace.shared.icon(for: UTType(association.identifier) ?? .data)
        }
    }
}
