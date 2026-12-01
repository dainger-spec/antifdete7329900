#if arch(arm64)
import AppKit
import BrowserCore
import UniformTypeIdentifiers

/// Both transfer folders for this VM. Only the guest outbox can supply a Finder file promise.
final class MachineFileReceiver: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSFilePromiseProviderDelegate {
    private let folders: VMLibrary.MachineFiles
    private let send: ([URL]) -> Void
    private let directions = NSSegmentedControl()
    private var fromGuest: Bool { directions.selectedSegment == 0 }
    private var directory: URL { fromGuest ? folders.filesFromGuest : folders.filesToGuest }
    private var words: [String: String]
    private let panel: NSPanel
    private let table = NSTableView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let save = NSButton()
    private let copies = OperationQueue()
    private var files: [URL] = []
    private var refreshing = false
    private var saving = false
    private var timer: Timer?

    init(folders: VMLibrary.MachineFiles, words: [String: String], machineName: String, send: @escaping ([URL]) -> Void) {
        self.folders = folders
        self.send = send
        self.words = words
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 285),
                        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()
        panel.title = machineName + " · " + label("files")
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 320, height: 220)
        panel.appearance = NSAppearance(named: .darkAqua)
        let column = NSTableColumn(identifier: .init("file"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = true
        table.rowHeight = 26
        table.dataSource = self
        table.delegate = self
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        message.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        message.textColor = .secondaryLabelColor
        directions.segmentCount = 2
        directions.trackingMode = .selectOne
        directions.selectedSegment = 0
        directions.target = self
        directions.action = #selector(changeDirection)
        updateLabels()
        save.bezelStyle = .rounded
        save.target = self
        save.action = #selector(saveSelected)
        let stack = NSStackView(views: [directions, message, scroll, save])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        panel.contentView = content
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 72),
            message.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        copies.maxConcurrentOperationCount = 1
        panel.center()
    }

    private func label(_ key: String) -> String { words["files." + key] ?? key }

    private func updateLabels() {
        directions.setLabel(label("fromVM"), forSegment: 0)
        directions.setLabel(label("toVM"), forSegment: 1)
        save.title = label(fromGuest ? "save" : "choose")
    }

    @objc private func changeDirection() {
        updateLabels()
        table.deselectAll(nil)
        apply([])
        refresh()
    }

    func updateWords(_ words: [String: String], machineName: String) {
        self.words = words
        panel.title = machineName + " · " + label("files")
        updateLabels()
        apply(files)
    }

    func show() {
        refresh()
        panel.makeKeyAndOrderFront(nil)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
            guard let self, self.panel.isVisible else { timer.invalidate(); return }
            self.refresh()
        }
    }

    private func refresh() {
        guard !refreshing else { return }
        refreshing = true
        let directory = directory
        Task { @MainActor [weak self] in
            let visible = await Task.detached(priority: .utility) {
                try? VMFileTransfer.outgoingFiles(in: directory)
            }.value
            guard let self else { return }
            self.refreshing = false
            guard self.directory == directory else { self.refresh(); return }
            self.apply(visible ?? [])
            if visible == nil { self.message.stringValue = self.label("unavailable") }
        }
    }

    private func apply(_ visible: [URL]) {
        message.stringValue = label(fromGuest ? (visible.isEmpty ? "empty" : "receive") : "incoming")
        if visible != files {
            let selection = Set(table.selectedRowIndexes.compactMap { files.indices.contains($0) ? files[$0] : nil })
            files = visible
            table.reloadData()
            table.selectRowIndexes(IndexSet(files.indices.filter { selection.contains(files[$0]) }), byExtendingSelection: false)
        }
        save.isEnabled = !saving && (!fromGuest || table.numberOfSelectedRows > 0)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { files.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let type = UTType(filenameExtension: files[row].pathExtension)
        let symbol = type?.conforms(to: .image) == true ? "photo" : "doc"
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        let field = NSTextField(labelWithString: files[row].lastPathComponent)
        field.lineBreakMode = .byTruncatingMiddle
        let cell = NSTableCellView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        field.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(icon)
        cell.addSubview(field)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 9),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) { save.isEnabled = !saving && (!fromGuest || table.numberOfSelectedRows > 0) }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard fromGuest else { return nil }
        let source = files[row]
        let type = UTType(filenameExtension: source.pathExtension) ?? .data
        let promise = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
        promise.userInfo = source
        return promise
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (provider.userInfo as? URL)?.lastPathComponent ?? "File"
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { copies }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        do {
            guard let source = provider.userInfo as? URL else { throw CocoaError(.fileNoSuchFile) }
            try VMFileTransfer.copy(source, to: url.deletingLastPathComponent(), name: url.lastPathComponent, fromGuest: true, unique: false)
            completionHandler(nil)
        } catch { completionHandler(error) }
    }

    @objc private func saveSelected() {
        if !fromGuest {
            let picker = NSOpenPanel()
            picker.canChooseDirectories = false
            picker.allowsMultipleSelection = true
            picker.beginSheetModal(for: panel) { [weak self] response in
                if response == .OK { self?.send(picker.urls) }
            }
            return
        }
        let selected = table.selectedRowIndexes.compactMap { files.indices.contains($0) ? files[$0] : nil }
        guard !saving, !selected.isEmpty, let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first else { return }
        saving = true
        save.isEnabled = false
        copies.addOperation { [weak self] in
            var failed: [String] = []
            for file in selected {
                do { try VMFileTransfer.copy(file, to: desktop, name: file.lastPathComponent, fromGuest: true) }
                catch { failed.append(file.lastPathComponent) }
            }
            let failures = failed
            OperationQueue.main.addOperation {
                guard let self else { return }
                self.saving = false
                let alert = NSAlert()
                alert.messageText = self.label(failures.isEmpty ? "saved" : "failed")
                alert.informativeText = failures.joined(separator: ", ")
                alert.beginSheetModal(for: self.panel)
                self.refresh()
            }
        }
    }
}
#endif
