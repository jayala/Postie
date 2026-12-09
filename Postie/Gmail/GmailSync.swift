import Foundation
import os

// Separate from basic reading so offline and test readers need not simulate history.
nonisolated protocol GmailSyncReading: GmailReading {
    func currentHistoryID() async throws -> String
    func history(startHistoryID: String, pageToken: String?) async throws -> GmailHistoryPage
    func metadata(id: String) async throws -> GmailConversation?
}

nonisolated struct GmailHistoryPage: Decodable, Sendable {
    struct Message: Decodable, Sendable { let id: String; let threadId: String }
    struct Change: Decodable, Sendable { let message: Message }
    struct Record: Decodable, Sendable {
        let id: String
        let messages: [Message]?
        let messagesAdded: [Change]?
        let messagesDeleted: [Change]?
        let labelsAdded: [Change]?
        let labelsRemoved: [Change]?

        var affectedMessages: [Message] {
            (messages ?? []) + [messagesAdded, messagesDeleted, labelsAdded, labelsRemoved]
                .flatMap { ($0 ?? []).map(\.message) }
        }
    }
    let history: [Record]?
    let nextPageToken: String?
    let historyId: String

    var affectedThreadIDs: Set<String> { Set((history ?? []).flatMap(\.affectedMessages).map(\.threadId)) }

    /// Threads with a message deleted in this page, and threads with any other kind of change.
    var deletedThreadIDs: Set<String> {
        Set((history ?? []).flatMap { ($0.messagesDeleted ?? []).map(\.message.threadId) })
    }
    var otherwiseChangedThreadIDs: Set<String> {
        Set((history ?? []).flatMap { record in
            [record.messagesAdded, record.labelsAdded, record.labelsRemoved].flatMap { ($0 ?? []).map(\.message.threadId) }
        })
    }

    /// Messages that arrived in the mailbox in this page: received, sent or saved as a draft.
    var addedMessageIDs: Set<String> {
        Set((history ?? []).flatMap { ($0.messagesAdded ?? []).map(\.message.id) })
    }

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.contains { $0 != "0" } && id.allSatisfy { $0.isASCII && $0.isNumber }
    }

    // History IDs are opaque decimal strings, not Ints and not contiguous counters.
    static func isAtLeast(_ id: String, _ previous: String) -> Bool {
        let lhs = String(id.drop(while: { $0 == "0" }))
        let rhs = String(previous.drop(while: { $0 == "0" }))
        return lhs.count == rhs.count ? lhs >= rhs : lhs.count > rhs.count
    }
}

nonisolated struct GmailProfile: Decodable, Sendable { let historyId: String }
nonisolated enum GmailSyncError: Error { case historyExpired }

nonisolated struct HistoryChanges: Sendable {
    let ids: Set<String>
    let deletedOnly: Set<String>
    let added: Set<String>
    let checkpoint: String
}

/// A message that has just arrived in the Inbox, still unread, and not one the account sent itself.
nonisolated struct NewMail: Equatable, Sendable {
    let threadID: String
    let messageID: String
    let senderName: String
    let senderEmail: String
    let subject: String
    let snippet: String
    let date: Date

    /// Whether a message with these labels is still new mail: unread in the Inbox, and not the account's own.
    /// Once it is read, archived, deleted or marked as spam, it no longer is.
    static func isNew(labels: Set<String>) -> Bool {
        labels.isSuperset(of: ["INBOX", "UNREAD"]) && labels.isDisjoint(with: ["SENT", "DRAFT", "SPAM", "TRASH"])
    }

    /// The messages among `added` that are new mail, oldest first. Whatever was read, archived or
    /// sent by the time the sync looked doesn't count.
    static func arrivals(_ added: Set<String>, in conversations: [GmailConversation]) -> [NewMail] {
        conversations.flatMap { conversation in
            conversation.messages.filter { message in
                added.contains(message.id) && isNew(labels: message.labelIDs)
            }.map { message in
                NewMail(threadID: conversation.id, messageID: message.id, senderName: message.senderName,
                        senderEmail: message.senderEmail, subject: conversation.subject, snippet: message.snippet, date: message.date)
            }
        }.sorted { ($0.date, $0.messageID) < ($1.date, $1.messageID) }
    }
}

nonisolated struct GmailSyncBatch: Sendable {
    var snapshots: [Mailbox: GmailPage] = [:]
    var conversations: [GmailConversation] = []
    var deletedThreadIDs: Set<String> = []
    /// Folders to forget, so that opening them again starts from a fresh snapshot.
    var droppedFolders: Set<Mailbox> = []
    let expectedHistoryID: String?
    var historyID: String
}

// The coordinator's bookkeeping stays on the main actor; the network work and merging it starts run off it.
// One owned operation per account reader. Folder switches and overlapping refreshes
// await the same operation; cancelling a view waiter doesn't cancel account sync.
// Reset/sign-out explicitly cancels it. Network work is staged before one DB commit.
@MainActor
final class GmailSyncCoordinator {
    private let api: any GmailSyncReading
    private let cache: GmailCacheSession
    private var running: Task<Void, Error>?
    private var operation = Generation()
    /// Called with mail that arrived in the Inbox since the last sync, once it has been saved. A first sync,
    /// or one that has to start over, announces nothing: everything would look new.
    var onNewMail: (([NewMail]) -> Void)?
    /// Called after every sync that saved something, once any new mail has been announced. Mail that was announced
    /// may have been read, archived or deleted since, here or anywhere else.
    var onSynced: (() -> Void)?

    init(api: any GmailSyncReading, cache: GmailCacheSession) {
        self.api = api
        self.cache = cache
    }

    func cancel() {
        running?.cancel()
        running = nil
        operation.advance()
    }

    /// Whether Gmail has changed since the last sync. This only asks for the mailbox's history ID, which costs
    /// far less than a sync. Before the first sync there is nothing to compare with, so it answers no.
    func hasChangesSinceLastSync() async throws -> Bool {
        guard let checkpoint = try await cache.historyID() else { return false }
        let current = try await api.currentHistoryID()
        return GmailHistoryPage.isAtLeast(current, checkpoint) && !GmailHistoryPage.isAtLeast(checkpoint, current)
    }

    private func announce(_ mail: [NewMail]) {
        guard !mail.isEmpty, !Task.isCancelled else { return }
        Log.sync.info("\(mail.count, privacy: .public) new messages in the Inbox")
        onNewMail?(mail)
    }

    private func synced() {
        guard !Task.isCancelled else { return }
        onSynced?()
    }

    func synchronize(mailbox: Mailbox) async throws {
        repeat {
            try Task.checkCancellation()
            let request: Generation
            let task: Task<Void, Error>
            if let running {
                request = operation
                task = running
            } else {
                operation.advance()
                request = operation
                task = Task { try await self.perform(mailbox: mailbox) }
                running = task
            }
            do { try await task.value }
            catch {
                if operation == request { running = nil }
                throw error
            }
            if operation == request { running = nil }
            try Task.checkCancellation()
            if mailbox == .outbox { return }
            if try await cache.loadMailbox(mailbox) != nil { return }
            // A folder first opened during another folder's bootstrap needs a
            // snapshot. Recheck the shared operation after this database await.
        } while true
    }

    @concurrent
    private func perform(mailbox: Mailbox) async throws {
        let checkpoint = try await cache.historyID()
        do {
            if let checkpoint {
                var batch = GmailSyncBatch(expectedHistoryID: checkpoint, historyID: checkpoint)
                // Capture history BEFORE initializing a newly visited folder.
                let changes = try await history(since: checkpoint)
                let changedIDs = try await relevant(changes)
                // Drafts are always re-listed: deleting one elsewhere is easy to miss in history, and the list is short.
                var needsSnapshot = mailbox == .drafts
                if !needsSnapshot { needsSnapshot = try await cache.loadMailbox(mailbox) == nil }
                if mailbox != .outbox, needsSnapshot {
                    batch.snapshots[mailbox] = try await api.mailbox(mailbox, pageToken: nil)
                }
                Log.sync.info("Incremental sync: \(changedIDs.count, privacy: .public) changed threads (\(changes.ids.count, privacy: .public) in history)")
                let fetched = try await metadata(ids: changedIDs)
                batch.conversations = fetched.conversations
                batch.deletedThreadIDs = fetched.deleted
                batch.historyID = changes.checkpoint
                try Task.checkCancellation()
                try await cache.applySync(batch)
                await announce(NewMail.arrivals(changes.added, in: fetched.conversations))
            } else {
                Log.sync.info("First sync, taking a full snapshot")
                try await rebuild(mailbox: mailbox, expectedHistoryID: nil)
            }
        } catch GmailSyncError.historyExpired {
            Log.sync.notice("The sync checkpoint expired, rebuilding from a fresh snapshot")
            // Only a history 404 expires the checkpoint; other endpoint errors propagate.
            // A fresh baseline + snapshot + replay replaces an expired checkpoint.
            try await rebuild(mailbox: mailbox, expectedHistoryID: checkpoint)
        }
        await synced()
    }

    @concurrent
    private func rebuild(mailbox: Mailbox, expectedHistoryID: String?) async throws {
        let baseline = try await api.currentHistoryID()
        guard GmailHistoryPage.validID(baseline) else { throw GmailError.invalidResponse }
        var batch = GmailSyncBatch(expectedHistoryID: expectedHistoryID, historyID: baseline)
        var mailboxes = Set(try await cache.cachedMailboxes())
        if mailbox != .outbox { mailboxes.insert(mailbox) }
        // Someone may have opened any number of labels, each of which would cost a page of requests here.
        batch.droppedFolders = mailboxes.filter { $0.isLabel && $0 != mailbox }
        mailboxes.subtract(batch.droppedFolders)
        for folder in mailboxes.sorted(by: { $0.rawValue < $1.rawValue }) {
            try Task.checkCancellation()
            batch.snapshots[folder] = try await api.mailbox(folder, pageToken: nil)
        }
        // Reconcile all previously loaded threads, not just the newest snapshot page.
        // Absence from one page is never evidence of account-wide deletion.
        let oldIDs = Set(try await cache.cachedThreadIDs())
        let old = try await metadata(ids: oldIDs)
        let replay = try await history(since: baseline)
        let changed = try await metadata(ids: relevant(replay))
        var merged = Dictionary(uniqueKeysWithValues: old.conversations.map { ($0.id, $0) })
        for conversation in changed.conversations { merged[conversation.id] = conversation }
        for id in changed.deleted { merged[id] = nil }
        batch.conversations = Array(merged.values)
        batch.deletedThreadIDs = old.deleted.subtracting(Set(changed.conversations.map(\.id))).union(changed.deleted)
        batch.historyID = replay.checkpoint
        try Task.checkCancellation()
        try await cache.applySync(batch)
    }

    @concurrent
    private func history(since checkpoint: String) async throws -> HistoryChanges {
        var ids: Set<String> = []
        var deleted: Set<String> = []
        var changed: Set<String> = []
        var added: Set<String> = []
        var token: String?
        var seen: Set<String> = []
        repeat {
            try Task.checkCancellation()
            let page: GmailHistoryPage
            do { page = try await api.history(startHistoryID: checkpoint, pageToken: token) }
            catch GmailError.http(404) { throw GmailSyncError.historyExpired }
            guard GmailHistoryPage.validID(page.historyId), GmailHistoryPage.isAtLeast(page.historyId, checkpoint),
                  page.affectedThreadIDs.allSatisfy({ !$0.isEmpty }) else { throw GmailError.invalidResponse }
            ids.formUnion(page.affectedThreadIDs)
            deleted.formUnion(page.deletedThreadIDs)
            changed.formUnion(page.otherwiseChangedThreadIDs)
            added.formUnion(page.addedMessageIDs)
            token = page.nextPageToken?.isEmpty == false ? page.nextPageToken : nil
            if let token {
                guard seen.insert(token).inserted else { throw GmailError.invalidResponse }
            } else {
                return HistoryChanges(ids: ids, deletedOnly: deleted.subtracting(changed), added: added, checkpoint: page.historyId)
            }
        } while true
    }

    // A thread history only shows being deleted from, and that was never cached, has nothing to show:
    // fetching it just returns 404. Cached ones are still fetched so they get removed or updated.
    private func relevant(_ changes: HistoryChanges) async throws -> Set<String> {
        guard !changes.deletedOnly.isEmpty else { return changes.ids }
        let cached = Set(try await cache.cachedThreadIDs())
        return changes.ids.subtracting(changes.deletedOnly.subtracting(cached))
    }

    @concurrent
    private func metadata(ids: Set<String>) async throws -> (conversations: [GmailConversation], deleted: Set<String>) {
        let api = api
        return try await withThrowingTaskGroup(of: (String, GmailConversation?).self) { group in
            var iterator = ids.sorted().makeIterator()
            for _ in 0..<min(6, ids.count) {
                if let id = iterator.next() { group.addTask { (id, try await api.metadata(id: id)) } }
            }
            var conversations: [GmailConversation] = []
            var deleted: Set<String> = []
            while let (id, conversation) = try await group.next() {
                try Task.checkCancellation()
                if let conversation {
                    guard conversation.id == id else { throw GmailError.invalidResponse }
                    conversations.append(conversation)
                } else { deleted.insert(id) }
                if let id = iterator.next() { group.addTask { (id, try await api.metadata(id: id)) } }
            }
            return (conversations, deleted)
        }
    }
}

extension GmailConversation {
    nonisolated func belongs(to mailbox: Mailbox) -> Bool {
        switch mailbox {
        case .inbox: labelIDs.contains("INBOX")
        case .drafts: labelIDs.contains("DRAFT")
        case .sent: labelIDs.contains("SENT")
        case .junk: labelIDs.contains("SPAM")
        case .trash: labelIDs.contains("TRASH")
        case .outbox: false
        case .archive:
            labelIDs.isDisjoint(with: ["INBOX", "DRAFT", "SPAM", "TRASH"])
                && messages.contains { $0.labelIDs.isDisjoint(with: ["INBOX", "SENT", "DRAFT", "SPAM", "TRASH"]) }
        case .starred: belongs(to: .label("STARRED"))
        case .label(let id):
            // Like Gmail's own list of a label, which leaves out what is in the Spam and the Trash.
            messages.contains { $0.labelIDs.contains(id) && $0.labelIDs.isDisjoint(with: ["SPAM", "TRASH"]) }
        }
    }
}
