import AppKit
import Combine
import DukouCore

@MainActor
final class WeChatQuickForward: ObservableObject {
    @Published var draft: WeChatForwardPreset { didSet { stored.draft = draft; persist() } }
    @Published private(set) var recent: [WeChatForwardPreset]
    @Published private(set) var applications: [RunningApp] = []
    @Published private(set) var isBusy = false
    @Published private(set) var isReadingChat = false
    @Published private(set) var status: String? {
        didSet { if isBusy, let status { hud.update(status: status) } }
    }
    @Published private(set) var error: String?
    @Published private(set) var elapsedSeconds: Double?
    /// The last run that stopped partway, while it can still be continued.
    @Published private(set) var interrupted: WeChatForwardInterruption?
    /// The note new messages would be added to, see `findNote`.
    @Published private(set) var note: WeChatNote?

    private static let key = "wechatQuickForward.v1"
    private static let worker = DispatchQueue(label: "dev.dukou.wechat.accessibility", qos: .userInitiated)
    private let defaults: UserDefaults
    private var stored: WeChatForwardPreferences
    private let model: AppModel
    private let shelf: ShelfController
    private let runner: ActionRunner
    private let authorization: AccessibilityAuthorization
    private let preferences: Preferences
    private var cancellation: WeChatCancellation?
    private var lastFolder: URL?
    private var lastTarget: (id: String, name: String, pastePath: Bool)?
    private var statusExpiry: Task<Void, Never>?
    private var findNoteTask: Task<WeChatNote?, Never>?
    private var findNoteGeneration = 0
    /// How far the run in progress has got, as the engine reports it after
    /// each batch. Becomes `interrupted` if the run stops before the end.
    private var exportedSoFar: WeChatForwardInterruption?
    private var observers = Set<AnyCancellable>()
    /// Only a full forward raises it. `readCurrentChat` is one AX read with no
    /// synthesized input, so there is nothing to keep the user's hands off.
    private let hud = AutomationHUD()
    /// Set by the app delegate, like `ActionRunner.openEntries`: a failure
    /// capsule over another app needs somewhere to send the user.
    var openSettings: ((SettingsTab) -> Void)?
    var otherAutomationIsBusy: () -> Bool = { false }
    var hudFrame: NSRect? { hud.frame }

    init(model: AppModel, shelf: ShelfController, runner: ActionRunner, authorization: AccessibilityAuthorization, preferences: Preferences, defaults: UserDefaults = .standard) {
        self.model = model; self.shelf = shelf; self.runner = runner; self.authorization = authorization; self.preferences = preferences; self.defaults = defaults
        stored = WeChatForwardPreferences.decode(defaults.data(forKey: Self.key))
        draft = stored.draft
        recent = stored.recent
        interrupted = stored.interrupted
        refreshApplications()
        runner.reservedFrame = { [weak self] in self?.hud.frame }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.publisher(for: name)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.refreshApplications() }
                .store(in: &observers)
        }
    }

    var canRun: Bool {
        !isBusy && !isReadingChat && !otherAutomationIsBusy() && !WeChatForwardPreset.normalizedChat(draft.chat).isEmpty && draft.range.isAvailableForAutomation &&
        (!draft.requiresFolder || draft.destinationFolder != nil) &&
        // Only a Markdown note can be added to; a ZIP is finished when it is made.
        (draft.range.unit != .sinceLast || draft.savesMarkdown) &&
        (draft.destinationFolder.map(\.isFileURL) ?? applications.contains { $0.id == draft.targetBundleIdentifier })
    }
    /// Enabled state for the form's primary Start button: requires a resolved
    /// note in `.sinceLast` mode, while synchronous `start(preset)` from
    /// Remembered Chats resolves the note directly on disk in `updateNote`.
    var canStartFromForm: Bool {
        canRun && (draft.range.unit != .sinceLast || note != nil)
    }
    /// The message a continued run starts from: shown while the chat in the
    /// form is the one a run stopped partway through and the range reaches
    /// past what that run exported.
    var resumableFrom: Int? {
        guard let interrupted, interrupted.chat == WeChatForwardPreset.normalizedChat(draft.chat),
              interrupted.canResume(draft.range) else { return nil }
        return interrupted.exported + 1
    }
    func refreshApplications() {
        applications = RunningApp.current(excluding: [Bundle.main.bundleIdentifier ?? "dev.dukou.Dukou", WeChatAccessibility.bundleIdentifier, "com.apple.finder"])
    }
    func chooseTarget(_ id: String) {
        guard !isBusy, let app = applications.first(where: { $0.id == id }) else { return }
        var preset = draft
        preset.targetBundleIdentifier = app.id
        preset.targetName = app.name
        preset.destinationFolder = nil
        draft = preset
        error = nil
    }
    func chooseFolder() {
        guard !isBusy else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.prompt = L10n.text("选择文件夹")
        panel.directoryURL = draft.destinationFolder
        guard panel.runModal() == .OK, let folder = panel.url, !isBusy else { return }
        save(to: folder)
    }
    private func save(to folder: URL) {
        if draft.destinationFolder == nil, !draft.targetBundleIdentifier.isEmpty {
            lastTarget = (draft.targetBundleIdentifier, draft.targetName, draft.pastePath)
        }
        var preset = draft
        preset.destinationFolder = folder
        preset.targetBundleIdentifier = ""
        preset.targetName = ""
        preset.pastePath = false
        draft = preset
        error = nil
    }
    /// The two halves of 送到. A preset holds one destination, so flipping
    /// between them would otherwise forget the other side each time; what was
    /// there is kept for as long as the window is, which is as long as anyone
    /// flips back and forth.
    func showApplications() {
        guard !isBusy, let folder = draft.destinationFolder else { return }
        lastFolder = folder
        var preset = draft
        preset.destinationFolder = nil
        if let lastTarget {
            preset.targetBundleIdentifier = lastTarget.id
            preset.targetName = lastTarget.name
            preset.pastePath = lastTarget.pastePath
        }
        draft = preset
        error = nil
    }
    func showFolder() {
        guard !isBusy, draft.destinationFolder == nil else { return }
        if let lastFolder { save(to: lastFolder) } else { chooseFolder() }
    }
    func use(_ preset: WeChatForwardPreset) { guard !isBusy else { return }; draft = preset; error = nil }
    /// The amount field's text. Held as a count, shown as digits, and filtered
    /// on the way in so the field can never carry something the range cannot be
    /// made of. Empty reads as zero, which the form marks invalid rather than
    /// silently correcting.
    var amountText: String { draft.range.value > 0 ? String(draft.range.value) : "" }
    func setAmount(_ text: String) {
        guard !isBusy else { return }
        draft.range.value = Int(WeChatForwardRange.digits(text)) ?? 0
    }
    /// Markdown comes with it: it is the only format that can be added to.
    func setUnit(_ unit: WeChatRangeUnit) {
        guard !isBusy else { return }
        draft.range.unit = unit
        if unit == .sinceLast { draft.markdown = true }
        error = nil
    }

    /// Looks for the note a run for new messages would add to, so the form
    /// can name it before anything is started.
    func findNote() async {
        findNoteTask?.cancel()
        findNoteGeneration += 1
        let generation = findNoteGeneration
        let chat = WeChatForwardPreset.normalizedChat(draft.chat)
        guard draft.range.unit == .sinceLast, !chat.isEmpty, let folder = draft.destinationFolder else {
            findNoteTask = nil
            note = nil
            return
        }
        let lookup = Task.detached(priority: .userInitiated) { () -> WeChatNote? in
            guard !Task.isCancelled else { return nil }
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            return WeChatNote.latest(chat: chat, in: folder)
        }
        findNoteTask = lookup
        let found = await lookup.value
        guard !Task.isCancelled,
              generation == findNoteGeneration,
              draft.range.unit == .sinceLast,
              WeChatForwardPreset.normalizedChat(draft.chat) == chat,
              draft.destinationFolder == folder else { return }
        note = found
    }

    func useMessageCount() {
        guard !isBusy else { return }
        draft.range = .init(unit: .messages, value: 100)
        error = nil; status = nil
    }
    func forget(_ preset: WeChatForwardPreset) {
        stored.recent.removeAll { $0.id == preset.id }
        recent = stored.recent
        persist()
    }
    private func persist() { if let data = try? JSONEncoder().encode(stored) { defaults.set(data, forKey: Self.key) } }

    /// A run that never finished a batch leaves the last interruption alone.
    private func rememberInterruption() {
        guard let exportedSoFar else { return }
        stored.interrupted = exportedSoFar
        interrupted = exportedSoFar
        self.exportedSoFar = nil
        persist()
    }

    private func forgetInterruption() {
        stored.interrupted = nil
        interrupted = nil
        persist()
    }

    func readCurrentChat() {
        guard !isBusy, !isReadingChat, !otherAutomationIsBusy() else { return }
        authorization.refresh()
        guard authorization.canRead else { authorization.guideIfNeeded(); return }
        isReadingChat = true; error = nil
        Task {
            defer { isReadingChat = false }
            do {
                let chat: String = try await withCheckedThrowingContinuation { continuation in
                    Self.worker.async { continuation.resume(with: Result { try WeChatAccessibility.currentChat() }) }
                }
                draft.chat = chat
            } catch { self.error = error.localizedDescription }
        }
    }

    func cancel() {
        // The HUD stays clickable for its fade-out, which starts before
        // `isBusy` clears. Without this, a late click on 取消 overwrote the
        // final status with 「正在停止…」 for a run that had already finished.
        guard isBusy, cancellation != nil else { return }
        cancellation?.cancel()
        status = L10n.text("正在停止…")
    }

    /// Exports what an interrupted run did not get to, and sends it on with
    /// what that run did export.
    func resume() {
        guard resumableFrom != nil else { return }
        start(resuming: true)
    }

    func start(_ saved: WeChatForwardPreset? = nil, resuming: Bool = false) {
        guard !isBusy, !isReadingChat, !otherAutomationIsBusy() else { return }
        if let saved { draft = saved }
        guard draft.range.unit == .messages || draft.range.unit.isOpenEnded else {
            status = nil
            error = WeChatAutomationError.timeRangeUnavailable.localizedDescription
            return
        }
        refreshApplications()
        if saved == nil, draft.range.unit == .sinceLast, draft.savesMarkdown, note == nil {
            error = WeChatNote.Failure.notFound.localizedDescription
            return
        }
        guard canRun else {
            error = L10n.text("请填写群名和有效范围，并选择一个正在运行的应用或文件夹。")
            return
        }
        authorization.refresh()
        guard authorization.isTrusted else { authorization.guideIfNeeded(); return }
        var preset = draft
        preset.chat = WeChatForwardPreset.normalizedChat(preset.chat)
        let targetPID: pid_t?
        if preset.destinationFolder != nil {
            preset.targetBundleIdentifier = ""
            preset.targetName = ""
            preset.pastePath = false
            targetPID = nil
        } else {
            guard let target = NSRunningApplication.runningApplications(withBundleIdentifier: preset.targetBundleIdentifier).first else { return }
            preset.targetName = target.localizedName ?? preset.targetName
            targetPID = target.processIdentifier
        }
        let token = WeChatCancellation()
        cancellation = token
        isBusy = true; error = nil; elapsedSeconds = nil
        let opening = preset.destinationFolder == nil ? L10n.text("等待开始微信转发…") : L10n.text("等待开始保存微信记录…")
        status = opening
        // The previous run's failure capsule is in the corner this is about to
        // take, and 再次执行 is usually clicked while it is still standing there.
        runner.dismissNotice()
        // Up before the first synthesized event, not when the automation gets
        // around to WeChat: the run may sit in `enqueueExclusive` behind a
        // share, and the seconds where nothing appears to be happening are
        // exactly the ones where the user reaches for the mouse.
        hud.show(status: opening) { [weak self] in self?.cancel() }
        let requestedAt = Date()
        runner.enqueueExclusive { [weak self] in
            guard let self else { return }
            await self.run(preset, targetPID: targetPID, requestedAt: requestedAt, token: token, resuming: resuming)
        }
    }

    /// A finished run's summary is news for a few seconds, not a fixture: the
    /// bar it is shown in is pinned, and left alone the line would stand there
    /// until the next run in place of the warning that belongs before one. A
    /// failure is `error`, which stays until something is changed.
    private func expireStatus() {
        statusExpiry?.cancel()
        let shown = status
        statusExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, !Task.isCancelled, !self.isBusy, self.status == shown else { return }
            self.status = nil
            self.elapsedSeconds = nil
        }
    }

    /// Exports back to where the chat's note ends and adds what is new to it.
    private func updateNote(_ preset: WeChatForwardPreset, inbox: Inbox, requestedAt: Date, extensionURL: URL, token: WeChatCancellation) async throws {
        guard let folder = preset.destinationFolder else { throw WeChatNote.Failure.notFound }
        let hud = self.hud
        let (note, added, received): (WeChatNote, Int, [ReadyBatch]) = try await withCheckedThrowingContinuation { continuation in
            Self.worker.async { [weak self] in
                continuation.resume(with: Result {
                    let scoped = folder.startAccessingSecurityScopedResource()
                    defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
                    guard let note = WeChatNote.latest(chat: preset.chat, in: folder) else { throw WeChatNote.Failure.notFound }
                    try QuickForwardFolderDelivery.validateFolder(note.folder)
                    let reader = InboxReader(inbox: inbox)
                    let engine = try WeChatAccessibility(chat: preset.chat, cancellation: token, progress: { [weak self] message in
                        DispatchQueue.main.async { self?.status = message }
                    }, makeRoom: { point in
                        DispatchQueue.main.sync { MainActor.assumeIsolated { hud.stepAside(from: point) } }
                    })
                    var records: [WeChatTranscriptRecord] = []
                    let capture = try engine.capture(range: preset.range, ready: inbox.ready, shelfExtension: extensionURL,
                                                     identifySelf: note.needsSelfSender, enough: { directory in
                        guard let batch = reader.batch(at: directory) else { throw WeChatAutomationError.invalidArchive }
                        records = WeChatNote.records(of: [batch]) + records
                        if note.covered(in: records) != nil { return true }
                        // Older than the end and still not seen: no use going
                        // through the rest of the chat for it.
                        guard !note.isPassed(by: records) else { throw WeChatNote.Failure.endNotFound }
                        return false
                    })
                    let directories = capture.directories
                    let batches = directories.reversed().compactMap { reader.batch(at: $0) }
                    guard batches.count == directories.count else { throw WeChatAutomationError.invalidArchive }
                    try token.check()
                    let added = try note.update(with: batches, saveImages: preset.saveImages, saveVideos: preset.saveVideos,
                                                selfSender: capture.selfSender, exportedAt: requestedAt, checkCancellation: token.check)
                    return (note, added, batches)
                })
            }
        }
        if stored.interrupted?.chat == preset.chat { forgetInterruption() }
        // The note has them. What came in along the way is not for the shelf.
        let reader = InboxReader(inbox: inbox)
        for batch in received {
            try? reader.markConsumed(itemIDs: Set(batch.items.map(\.id)), in: batch.id)
            try? reader.recordOutcome(BatchOutcome(kind: .delivered, at: Date()), targetName: note.folder.path, for: batch.id)
            try? reader.recordChatName(preset.chat, for: batch.id)
        }
        stored.recordSuccess(preset)
        recent = stored.recent
        draft = stored.draft
        persist()
        await findNote()
        status = added == 0
            ? L10n.format("%@ 已是最新，没有新消息", note.file.lastPathComponent)
            : L10n.format("已把 %d 条新消息加入 %@", added, note.file.lastPathComponent)
        if added > 0 { NSWorkspace.shared.activateFileViewerSelecting([note.file]) }
    }

    private func run(_ preset: WeChatForwardPreset, targetPID: pid_t?, requestedAt: Date, token: WeChatCancellation, resuming: Bool) async {
        let started = ProcessInfo.processInfo.systemUptime
        var deferredIntake = false
        exportedSoFar = nil
        defer {
            hud.hide()
            if deferredIntake { model.resumeIntake(); shelf.resumePresentation() }
            elapsedSeconds = ProcessInfo.processInfo.systemUptime - started
            cancellation = nil
            isBusy = false
            expireStatus()
        }
        do {
            try token.check()
            guard Date().timeIntervalSince(requestedAt) <= BatchIntent.freshnessWindow else { throw WeChatAutomationError.focusChanged }
            guard let inbox = model.inbox else { throw WeChatAutomationError.receiptTimeout }
            if preset.destinationFolder == nil {
                guard let targetPID, NSRunningApplication(processIdentifier: targetPID)?.bundleIdentifier == preset.targetBundleIdentifier else {
                    throw AutoPaste.Failure.didNotBecomeActive(name: preset.targetName)
                }
            }
            var earlier: WeChatForwardInterruption?
            if resuming {
                guard var record = stored.interrupted, record.chat == preset.chat, record.canResume(preset.range) else {
                    throw WeChatAutomationError.resumeLost
                }
                // Cleared from 记录 or aged out, those files cannot go along
                // with the rest any more; where they ended still says where to
                // carry on from.
                let reader = InboxReader(inbox: inbox)
                if !record.batches.allSatisfy({ reader.batch(at: inbox.ready.appendingPathComponent($0))?.items.count == 1 }) {
                    guard !preset.requiresFolder else { throw WeChatAutomationError.resumeLost }
                    record.batches = []
                    record.counts = []
                }
                earlier = record
            }
            let extensionURL = Bundle.main.bundleURL.appendingPathComponent("Contents/PlugIns/DukouShare.appex")
            model.deferIntake()
            shelf.suspendPresentation()
            deferredIntake = true
            let hud = self.hud
            if preset.range.unit == .sinceLast {
                try await updateNote(preset, inbox: inbox, requestedAt: requestedAt, extensionURL: extensionURL, token: token)
                return
            }
            let capture: WeChatCapture = try await withCheckedThrowingContinuation { continuation in
                Self.worker.async { [weak self] in
                    continuation.resume(with: Result {
                        if let folder = preset.destinationFolder { try QuickForwardFolderDelivery.validateFolder(folder) }
                        try token.check()
                        let engine = try WeChatAccessibility(chat: preset.chat, cancellation: token, progress: { [weak self] message in
                            DispatchQueue.main.async { self?.status = message }
                        }, makeRoom: { point in
                            // Waited for: the click goes out right after.
                            DispatchQueue.main.sync { MainActor.assumeIsolated { hud.stepAside(from: point) } }
                        })
                        return try engine.capture(range: preset.range, ready: inbox.ready, shelfExtension: extensionURL,
                                                  identifySelf: preset.htmlPreview, resuming: earlier, onBatch: { [weak self] record in
                            // Waited for, like `makeRoom`: the run's outcome
                            // must not reach the main thread ahead of it.
                            DispatchQueue.main.sync { MainActor.assumeIsolated { self?.exportedSoFar = record } }
                        })
                    })
                }
            }
            // Every message is in hand from here: whatever goes wrong next,
            // there is nothing left to carry on.
            exportedSoFar = nil
            if stored.interrupted?.chat == preset.chat { forgetInterruption() }
            try token.check()
            let reader = InboxReader(inbox: inbox)
            guard capture.messageCount > 0 else {
                status = L10n.text("这个时间范围内没有消息。")
                return
            }
            let originals = capture.directories.reversed().compactMap { reader.batch(at: $0) }
            let counts = Array(capture.batchMessageCounts.reversed())
            guard !originals.isEmpty, originals.count == capture.directories.count, originals.count == counts.count,
                  originals.allSatisfy({ $0.items.count == 1 }) else { throw WeChatAutomationError.invalidArchive }
            let merging = (preset.mergeArchives || preset.savesMarkdown) && originals.count > 1
            let removingMedia = !preset.saveImages || !preset.saveVideos
            let repackaging = merging || preset.htmlPreview || preset.savesMarkdown || removingMedia
            let nameTemplate = preferences.archiveNameTemplate
            status = preset.savesMarkdown ? L10n.text("正在生成 Markdown…") : preset.htmlPreview ? L10n.text("正在生成 HTML 预览…")
                : merging ? L10n.text("正在合并聊天记录…") : removingMedia ? L10n.text("正在整理聊天记录…") : L10n.text("正在整理文件名…")
            let preparedDirectories: [URL] = try await withCheckedThrowingContinuation { continuation in
                Self.worker.async {
                    continuation.resume(with: Result {
                        try WeChatExportArchive.prepare(originals, chat: preset.chat, fallbackCounts: counts,
                                                        mergeArchives: preset.mergeArchives, htmlPreview: preset.htmlPreview, markdown: preset.savesMarkdown,
                                                        saveImages: preset.saveImages, saveVideos: preset.saveVideos, in: inbox, selfSender: capture.selfSender, exportedAt: requestedAt,
                                                        nameTemplate: nameTemplate, checkCancellation: token.check)
                    })
                }
            }
            let batches = preparedDirectories.compactMap { reader.batch(at: $0) }
            guard batches.count == preparedDirectories.count, batches.allSatisfy({ $0.items.count == 1 }) else { throw WeChatAutomationError.invalidArchive }
            // Once the prepared ZIPs exist, show their receipts on cancellation.
            // The native inputs remain recoverable in history with their bytes.
            if repackaging {
                for original in originals { try reader.markConsumed(itemIDs: Set(original.items.map(\.id)), in: original.id) }
            }
            try token.check()
            let urls = batches.flatMap { $0.items.map(\.url) }
            let destinationName = preset.destinationFolder?.path ?? preset.targetName
            if let folder = preset.destinationFolder {
                status = L10n.format("正在保存到 %@…", destinationName)
                let _: [URL] = try await withCheckedThrowingContinuation { continuation in
                    Self.worker.async {
                        continuation.resume(with: Result {
                            try preset.savesMarkdown
                                ? QuickForwardFolderDelivery.saveUnpacked(urls, to: folder, checkCancellation: token.check)
                                : QuickForwardFolderDelivery.save(urls, to: folder, checkCancellation: token.check)
                        })
                    }
                }
            } else {
                guard let targetPID else { throw AutoPaste.Failure.didNotBecomeActive(name: preset.targetName) }
                status = L10n.format("正在粘贴到 %@…", preset.targetName)
                // Read from WeChat's own receipts: a merged ZIP's combined TXT
                // no longer parses into dated records. Left as they were, the
                // receipts have just been renamed, and `batches` has the names.
                let natives = (repackaging ? originals : batches).flatMap { $0.items.map(\.url) }
                let span = await Task.detached { WeChatNativeArchive.span(of: natives) }.value
                let prompt = preferences.promptAttachment(for: .wechat, chat: preset.chat, span: span)
                let plan = PastePlan.make(urls: urls, pathOnly: preset.pastePath, prompt: prompt?.text)
                try await AutoPaste.pasteIntoRunning(pid: targetPID, bundleIdentifier: preset.targetBundleIdentifier, displayName: preset.targetName,
                                                   plan: plan, checkCancellation: token.check)
                if let prompt, let span { preferences.chatMemory.advance(preset.chat, prompt: prompt.id, to: span.end) }
            }
            // Delivery has committed. A late cancellation must not strand
            // saved files without their receipt or remembered destination.
            // Initialising only our own receipts above leaves other arrivals
            // untouched. When intake resumes those still receive their actions.
            var savedOutcome = true
            for batch in repackaging ? originals + batches : batches {
                do {
                    try reader.markConsumed(itemIDs: Set(batch.items.map(\.id)), in: batch.id)
                    try reader.recordOutcome(BatchOutcome(kind: .delivered, at: Date()), targetName: destinationName, for: batch.id)
                    try reader.recordChatName(preset.chat, for: batch.id)
                } catch { savedOutcome = false }
            }
            stored.recordSuccess(preset)
            recent = stored.recent
            draft = stored.draft
            persist()
            if preset.destinationFolder != nil {
                // The folder's name, not its path: the bar has one line, and
                // the folder itself opens beside it.
                let folderName = preset.destinationFolder.map { $0.lastPathComponent.isEmpty ? $0.path : $0.lastPathComponent } ?? destinationName
                status = preset.savesMarkdown
                    ? L10n.format("已保存 Markdown 笔记到 %@ · 约 %d 条消息", folderName, capture.messageCount)
                    : L10n.format("已保存 %d 个 ZIP 到 %@ · 约 %d 条消息", urls.count, folderName, capture.messageCount)
                if !capture.startRechecked {
                    error = L10n.text("文件已保存，但没能复核最早的一条。请对照微信检查导出的开头。")
                } else if preset.requiresFolder, capture.selectedCount != capture.messageCount {
                    error = L10n.format("选中 %d 条，文件中识别到约 %d 条。请核对微信导出的记录。", capture.selectedCount, capture.messageCount)
                }
                if !savedOutcome { error = L10n.text("文件已保存，但部分记录状态未能保存。") }
                if let folder = preset.destinationFolder { NSWorkspace.shared.open(folder) }
            } else {
                status = L10n.format("已向 %@ 粘贴 %d 个 ZIP · 约 %d 条消息", preset.targetName, urls.count, capture.messageCount)
                if !savedOutcome { error = L10n.text("粘贴已完成，但部分记录状态未能保存。") }
            }
        } catch is CancellationError {
            rememberInterruption()
            status = L10n.text("已取消，已收到的文件保留在暂存架。")
        } catch {
            if case WeChatAutomationError.resumeLost = error { forgetInterruption() } else { rememberInterruption() }
            status = nil
            self.error = error.localizedDescription
            // 设置 is behind WeChat by now and usually closed altogether, so the
            // failure is also said on the capsule the rest of Dukou uses.
            hud.hide()
            runner.notify(
                L10n.format("快捷微信转发失败：%@", error.localizedDescription),
                action: ToastPresenter.Action(title: L10n.text("打开设置")) { [weak self] in
                    self?.openSettings?(.wechat)
                }
            )
        }
    }
}
