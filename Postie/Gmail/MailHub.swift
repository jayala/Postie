import Foundation
import Observation
import SwiftUI
import os

/// A Gmail thread ID is only unique within one account, so merged lists identify conversations by both.
nonisolated struct ConversationKey: Hashable, Sendable {
    let accountID: String
    let threadID: String
}

struct MergedConversation: Identifiable, Equatable {
    let key: ConversationKey
    let conversation: GmailConversation
    var id: ConversationKey { key }
}

/// The groups of a Priority Inbox, in the order they are shown.
nonisolated enum InboxSection: String, CaseIterable, Identifiable, Sendable {
    case importantAndUnread, starred, everythingElse

    var id: Self { self }

    /// The first group the conversation fits. It only ever shows in one, because a list row can't appear twice.
    init(_ conversation: GmailConversation) {
        if conversation.isImportant, conversation.isUnread { self = .importantAndUnread }
        else if conversation.isStarred { self = .starred }
        else { self = .everythingElse }
    }

    var title: String {
        switch self {
        case .importantAndUnread: String(localized: "Important and unread")
        case .starred: String(localized: "Starred")
        case .everythingElse: String(localized: "Everything else")
        }
    }
}

/// One group of the list. A collapsed one shows no rows but still counts them.
struct MergedSection: Identifiable {
    let section: InboxSection
    let conversations: [MergedConversation]
    let count: Int
    let isCollapsed: Bool
    var id: InboxSection { section }
}

/// The conversations the list shows, with the lookups the UI needs done once instead of on every read.
struct MergedList {
    /// The rows on screen, in the order shown. Selection and keyboard navigation follow this.
    let conversations: [MergedConversation]
    let keys: [ConversationKey]
    /// Empty when the list isn't grouped.
    let sections: [MergedSection]
    private let byKey: [ConversationKey: MergedConversation]

    init(_ conversations: [MergedConversation] = []) {
        self.conversations = conversations
        keys = conversations.map(\.key)
        sections = []
        byKey = Dictionary(conversations.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Groups the conversations. `placements` overrides the group of the conversations being kept in place.
    init(grouping all: [MergedConversation], collapsed: Set<InboxSection>, placements: [ConversationKey: InboxSection]) {
        let groups = Dictionary(grouping: all) { placements[$0.key] ?? InboxSection($0.conversation) }
        let present = InboxSection.allCases.filter { groups[$0] != nil }
        // A group on its own needs no heading, and without one nothing could expand it again.
        sections = present.count < 2 ? [] : present.map { section in
            let rows = groups[section] ?? []
            let isCollapsed = collapsed.contains(section)
            return MergedSection(section: section, conversations: isCollapsed ? [] : rows, count: rows.count, isCollapsed: isCollapsed)
        }
        conversations = sections.isEmpty ? all : sections.flatMap(\.conversations)
        keys = conversations.map(\.key)
        byKey = Dictionary(all.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Finds a conversation in collapsed groups too.
    subscript(key: ConversationKey) -> MergedConversation? { byKey[key] }
    /// How many conversations are loaded, counting those in collapsed groups.
    var count: Int { byKey.count }
    var isEmpty: Bool { byKey.isEmpty }
    /// Whether the list ends in a collapsed group, whose rows can't scroll into view.
    var endsCollapsed: Bool { sections.last?.isCollapsed ?? false }
}

/// A conversation as it was before being archived or trashed, which is what putting it back takes.
struct RemovedConversation {
    let key: ConversationKey
    let conversation: GmailConversation
    /// The search it left, if any. It only returns to those results while they are still on screen.
    fileprivate let searchGeneration: Generation
}

/// Where a search looks.
enum SearchScope: Hashable {
    case folder, allMail
}

/// An account that can send mail, as offered in the composer's From picker.
struct SendingAccount: Identifiable, Hashable {
    let id: String
    let email: String
}

/// Something worth telling the person about, possibly with a way to fix it.
struct HubNotice: Identifiable, Equatable {
    enum Fix: Equatable { case reconnect(accountID: String), retry }
    let id: String
    let message: String
    var isError = false
    var fix: Fix?
}

/// One connected account: its reader, its cache and its own background sync.
@MainActor
final class AccountSession: Identifiable {
    let identity: GoogleIdentity
    let reader: GmailReaderStore
    private var syncTask: Task<Void, Never>?

    var id: String { identity.id }
    var email: String { identity.email }

    init(identity: GoogleIdentity, reader: GmailReaderStore) {
        self.identity = identity
        self.reader = reader
    }

    /// How long to wait between full refreshes: two minutes while Postie is the app in front, five otherwise.
    /// Coming back to the window refreshes at once, so the wait only matters while it is not being looked at.
    static func defaultInterval() -> Duration { NSApplication.shared.isActive ? .seconds(120) : .seconds(300) }

    /// How often to ask Gmail whether anything has changed in between, so new mail shows up within this long.
    /// The answer is a single number, so asking costs far less than a refresh.
    static let checkInterval: Duration = .seconds(30)

    /// Refreshes now and then, for as long as the session lives, and sooner when Gmail has something new.
    func startSyncing(interval: @escaping @MainActor () -> Duration = AccountSession.defaultInterval,
                      checkInterval: Duration = AccountSession.checkInterval) {
        guard syncTask == nil else { return }
        let reader = reader
        syncTask = Task {
            await reader.refresh()
            var lastRefresh = ContinuousClock.now
            while !Task.isCancelled {
                if reader.mailboxError != nil {
                    // After a failure (often Gmail rate limiting) give it room instead of asking again at once.
                    do { try await Task.sleep(for: interval() * 5) } catch { return }
                } else {
                    do { try await Task.sleep(for: checkInterval) } catch { return }
                    if ContinuousClock.now - lastRefresh < interval(), await !reader.hasChangesSinceLastSync() { continue }
                }
                await reader.refresh()
                lastRefresh = .now
            }
        }
    }

    func stop() {
        syncTask?.cancel()
        syncTask = nil
        reader.reset()
    }
}

/// Every connected account's mail. The folders show the selected account; All Inboxes merges every account's inbox.
/// Each conversation stays tied to its account, so actions and replies go to the right one.
@MainActor
@Observable
final class MailHub {
    let accounts: AccountStore
    private(set) var sessions: [AccountSession] = []
    private(set) var mailbox: Mailbox = .inbox
    /// Stays set with a single account, so All Inboxes is back as soon as a second one is added.
    private var wantsAllInboxes = true
    private(set) var isPreparing: Bool
    private(set) var storageError: String?
    private(set) var searchQuery = ""
    private(set) var searchScope: SearchScope = .allMail
    private var searchList = MergedList()
    private(set) var isSearching = false
    private var isLoadingMoreSearchResults = false
    private(set) var searchError: String?
    private var searchVersion = 0
    private(set) var calendarResponses: [CalendarResponseKey: CalendarInvitation.Response] = [:]
    private(set) var calendarRepliesInFlight: Set<CalendarResponseKey> = []
    /// Groups the Inbox into sections, like Gmail's Priority Inbox. Gmail doesn't tell apps its own setting, so this is Postie's.
    var usesPriorityInbox: Bool {
        didSet {
            guard usesPriorityInbox != oldValue else { return }
            settleSections()
            preferences?.set(usesPriorityInbox, forKey: SettingsKey.usesPriorityInbox)
            for session in sessions { session.reader.loadsPriorityThreads = usesPriorityInbox }
            if usesPriorityInbox { Task { await refresh() } }
        }
    }
    /// After archiving or deleting the open conversation, whether the next one opens. Without it, as in Gmail by
    /// default, nothing is selected and the list is back, which is what No Split shows.
    var opensNextAfterRemoval: Bool {
        didSet { preferences?.set(opensNextAfterRemoval, forKey: SettingsKey.opensNextAfterRemoval) }
    }
    /// Whether the list leaves out read mail. It applies to the folder on screen, so choosing another one turns it off.
    var showsOnlyUnread = false {
        didSet {
            guard showsOnlyUnread != oldValue else { return }
            for session in sessions { session.reader.loadsUnreadThreads = showsOnlyUnread }
            // Asks Gmail for the unread mail further back than the list has loaded.
            if showsOnlyUnread { Task { await refresh() } }
        }
    }
    private(set) var collapsedSections: Set<InboxSection>
    /// The account the open label belongs to. Another account may well have a label with the same ID.
    private var labelOwnerID: String?
    /// The nested labels collapsed in the sidebar, by account. Anything new starts out expanded.
    private var collapsedLabelGroups: [String: [String]]
    /// The section each conversation opened in this folder was in when first selected. Reading or flagging one doesn't move
    /// it from under you, during or after reading it, until `settleSections` runs while the list isn't being looked at.
    private var heldSections: [ConversationKey: InboxSection] = [:]
    /// The selected conversations, which stay in the list when the unread filter would leave them out, so reading one doesn't close it.
    private var heldConversations: Set<ConversationKey> = []
    /// The widths the columns were dragged to. The split view lays them out, so this changing updates no view.
    @ObservationIgnored private var columnWidths: [MailColumn: CGFloat] = [:]
    @ObservationIgnored private var folderListCache: FolderListCache?
    @ObservationIgnored private var searchTokens: [String: String] = [:]
    @ObservationIgnored private var searchGeneration = Generation()
    /// Drafts being edited, so opening one again brings its window forward.
    @ObservationIgnored private var openDrafts: [DraftRef: OpenDraftWindow] = [:]
    /// Accounts that needed signing in again when `reconcile` last ran, to notice the ones that have been reconnected.
    @ObservationIgnored private var disconnectedIDs: Set<String> = []
    /// Called with the ID of an account and the mail that has just arrived in its Inbox. Notifications come from this.
    @ObservationIgnored var onNewMail: ((String, [NewMail]) -> Void)?
    /// Called with the ID of an account after a sync has saved its changes, so notifications about mail that
    /// has been read, archived or deleted since can go.
    @ObservationIgnored var onSynced: ((String) -> Void)?
    /// What a notification asked to show, until a mail window takes it, which may only be once one has opened.
    private(set) var revealRequest: RevealRequest?

    @ObservationIgnored private var cache: GmailCache?
    /// Mail written but not yet sent, kept on disk until Gmail has it.
    @ObservationIgnored private(set) var outbox: Outbox!
    @ObservationIgnored private let persistsMail: Bool
    @ObservationIgnored private let syncsInBackground: Bool
    @ObservationIgnored private let preferences: UserDefaults?
    @ObservationIgnored private let makeAPI: (@MainActor (String) -> any GmailReading)?

    /// `makeAPI` supplies local mail; `cache` lets regression mode/tests use SQLite without opening the real database.
    /// Without `preferences`, how the list is arranged is forgotten on quitting.
    init(accounts: AccountStore, persistsMail: Bool = true, syncsInBackground: Bool = true, preferences: UserDefaults? = nil,
         cache: GmailCache? = nil, outboxStore: OutboxStore? = nil, makeAPI: (@MainActor (String) -> any GmailReading)? = nil) {
        self.accounts = accounts
        self.persistsMail = persistsMail
        self.syncsInBackground = syncsInBackground
        self.preferences = preferences
        usesPriorityInbox = preferences?.bool(forKey: SettingsKey.usesPriorityInbox) ?? false
        opensNextAfterRemoval = preferences?.bool(forKey: SettingsKey.opensNextAfterRemoval) ?? false
        collapsedSections = Set((preferences?.stringArray(forKey: SettingsKey.collapsedInboxSections) ?? []).compactMap(InboxSection.init(rawValue:)))
        collapsedLabelGroups = preferences?.dictionary(forKey: SettingsKey.collapsedLabelGroups) as? [String: [String]] ?? [:]
        for column in MailColumn.allCases {
            if let saved = preferences?.object(forKey: column.settingsKey) as? Double { columnWidths[column] = saved }
        }
        self.cache = cache
        self.makeAPI = makeAPI
        isPreparing = persistsMail && cache == nil
        // Previews and tests must not touch the real outbox.
        let store = outboxStore ?? (persistsMail ? OutboxStore()
            : OutboxStore(root: URL.temporaryDirectory.appending(path: "PostieOutbox-" + UUID().uuidString, directoryHint: .isDirectory)))
        outbox = Outbox(store: store, canSend: { [weak self] in self?.canDeliver(for: $0) ?? false },
                        deliver: { [weak self] in try await self?.deliver($0) })
    }

    // MARK: Lifecycle

    func prepare() async {
        defer { isPreparing = false }
        if persistsMail { outbox.startMonitoringNetwork() }
        await outbox.load()
        guard persistsMail, cache == nil else { return }
        do {
            cache = try await GmailCache.open()
        } catch {
            Log.cache.error("Could not open the mail cache: \(error.localizedDescription)")
            storageError = String(localized: "Unable to open saved mail. You can connect Gmail, but new mail may not be saved locally.")
        }
    }

    /// Makes the sessions match the connected accounts. Cheap to call whenever the accounts change.
    func reconcile() async {
        let connected = accounts.accounts
        let stillDisconnected = Set(connected.filter(\.needsReconnect).map(\.id))
        let reconnected = disconnectedIDs.subtracting(stillDisconnected)
        disconnectedIDs = stillDisconnected
        for session in sessions where !connected.contains(where: { $0.id == session.id }) {
            session.stop()
        }
        sessions.removeAll { session in !connected.contains { $0.id == session.id } }
        for entry in connected where !sessions.contains(where: { $0.id == entry.id }) {
            guard let session = await makeSession(for: entry.identity) else { continue }
            guard !Task.isCancelled, accounts.accounts.contains(where: { $0.id == entry.id }),
                  !sessions.contains(where: { $0.id == entry.id }) else { session.stop(); continue }
            sessions.append(session)
            if syncsInBackground, persistsMail { session.startSyncing() }
        }
        // Keep the order the accounts were added in, however long each took to open.
        let order = connected.map(\.id)
        sessions.sort { (order.firstIndex(of: $0.id) ?? 0) < (order.firstIndex(of: $1.id) ?? 0) }
        // Their readers still hold the error from before signing in; look for mail now instead of at the next slow retry.
        for id in reconnected { await session(for: id)?.reader.refresh() }
        // Mail that was waiting for the account to sign in can go out now.
        outbox.kick()
    }

    private func makeSession(for identity: GoogleIdentity) async -> AccountSession? {
        let accounts = accounts
        let id = identity.id
        let api = makeAPI?(id) ?? GmailAPI { try await accounts.accessToken(for: id) }
        var savedSession: GmailCacheSession?
        if let cache {
            do { savedSession = try await cache.session(for: CachedGmailAccount(id: id, email: identity.email)) }
            catch is CancellationError { return nil }
            catch {
                Log.cache.error("Could not open the account cache: \(error.localizedDescription)")
                storageError = String(localized: "Unable to open the account cache. This session will use online mail only.")
            }
        }
        let reader = GmailReaderStore(api: api, mailbox: mailbox.isLabel ? .inbox : mailbox, cache: savedSession)
        reader.loadsPriorityThreads = usesPriorityInbox
        reader.loadsUnreadThreads = showsOnlyUnread
        reader.onNewMail = { [weak self] mail in self?.received(mail, accountID: id) }
        reader.onSynced = { [weak self] in
            guard let self, sessions.contains(where: { $0.id == id }) else { return }
            onSynced?(id)
        }
        await reader.restoreCachedMailbox()
        return AccountSession(identity: identity, reader: reader)
    }

    private func received(_ mail: [NewMail], accountID: String) {
        // An account removed while its last sync was finishing has nothing more to say.
        guard sessions.contains(where: { $0.id == accountID }) else { return }
        onNewMail?(accountID, mail)
    }

    /// Those of these messages of an account that are still unread in its Inbox. Nil when that can't be told,
    /// such as for an account that isn't open.
    func newMessageIDs(among ids: [String], accountID: String) async -> Set<String>? {
        await session(for: accountID)?.reader.newMessageIDs(among: ids)
    }

    /// Deletes the account's downloaded mail, then forgets the account. Does nothing if the mail cannot be removed.
    func removeAccount(_ id: String) async {
        do { try await cache?.removeAccount(id: id) }
        catch {
            Log.cache.error("Could not delete the account's cached mail: \(error.localizedDescription)")
            // Do not claim a successful removal while leaving an offline copy of the mail behind.
            accounts.error = String(localized: "Unable to remove locally cached mail. The account was not removed.")
            return
        }
        Log.accounts.info("Removed an account and its cached mail")
        sessions.first { $0.id == id }?.stop()
        sessions.removeAll { $0.id == id }
        calendarResponses = calendarResponses.filter { $0.key.accountID != id }
        await outbox.removeAll(accountID: id)
        accounts.remove(id)
        if collapsedLabelGroups.removeValue(forKey: id) != nil {
            preferences?.set(collapsedLabelGroups, forKey: SettingsKey.collapsedLabelGroups)
        }
        await AttachmentFiles.removeAll(accountID: id)
    }

    // MARK: Folders

    /// All Inboxes only means something with more than one account.
    var canShowAllInboxes: Bool { hasMultipleAccounts }
    var isShowingAllInboxes: Bool { wantsAllInboxes && canShowAllInboxes }
    var selection: MailboxSelection { isShowingAllInboxes ? .allInboxes : .folder(mailbox) }

    /// What to call the folder on screen. Only the account knows what a label is called.
    var selectionTitle: String {
        if case .label(let id) = mailbox, let label = selectedSession?.reader.labels.first(where: { $0.id == id }) {
            return label.shortName
        }
        return selection.title
    }

    /// The selected account's labels, also while All Inboxes is showing. Opening one leaves All Inboxes for that account.
    var labelTree: LabelTree { selectedSession?.reader.labelTree ?? LabelTree() }

    /// Whether the open label can't be shown anymore: it was deleted in Gmail, or its account was removed.
    var openLabelIsGone: Bool {
        guard case .label(let id) = mailbox else { return false }
        guard let session = selectedSession, session.id == labelOwnerID else { return true }
        return !session.reader.labels.contains { $0.id == id }
    }

    func isLabelGroupExpanded(_ path: String) -> Bool {
        guard let id = selectedSession?.id else { return true }
        return !(collapsedLabelGroups[id] ?? []).contains(path)
    }

    func setLabelGroup(_ path: String, expanded: Bool) {
        guard let id = selectedSession?.id else { return }
        var collapsed = Set(collapsedLabelGroups[id] ?? [])
        if expanded { collapsed.remove(path) } else { collapsed.insert(path) }
        collapsedLabelGroups[id] = collapsed.isEmpty ? nil : collapsed.sorted()
        preferences?.set(collapsedLabelGroups, forKey: SettingsKey.collapsedLabelGroups)
    }

    /// The width a column was last dragged to, or its default.
    func columnWidth(_ column: MailColumn) -> CGFloat {
        let range = column.widthRange
        return min(max(columnWidths[column] ?? column.defaultWidth, range.lowerBound), range.upperBound)
    }

    /// Remembers a column's width. Without one, the column goes back to its default.
    func setColumnWidth(_ width: CGFloat?, for column: MailColumn) {
        columnWidths[column] = width
        preferences?.set(width.map(Double.init), forKey: column.settingsKey)
    }

    func show(_ selection: MailboxSelection) {
        showsOnlyUnread = false
        settleSections()
        switch selection {
        case .allInboxes:
            wantsAllInboxes = true
            changeMailbox(.inbox)
        case .folder(let mailbox):
            wantsAllInboxes = false
            changeMailbox(mailbox)
        }
    }

    /// Shows the account's mail: the folder that is open, or its Inbox when coming from All Inboxes or a label.
    func selectAccount(_ id: String) {
        showsOnlyUnread = false
        settleSections()
        accounts.selectAccount(id)
        wantsAllInboxes = false
        if mailbox.isLabel { changeMailbox(.inbox) }
    }

    /// Every reader follows the folder, whichever account is showing, so switching accounts is instant.
    /// The exception is a label, which only exists in the account on screen. The others stay where they are until the next folder.
    private func changeMailbox(_ mailbox: Mailbox) {
        guard self.mailbox != mailbox else { return }
        self.mailbox = mailbox
        if mailbox.isLabel {
            labelOwnerID = selectedSession?.id
            selectedSession?.reader.changeMailbox(mailbox)
        } else {
            labelOwnerID = nil
            for session in sessions { session.reader.changeMailbox(mailbox) }
        }
    }

    private var selectedSession: AccountSession? {
        sessions.first { $0.id == accounts.selectedAccount?.id } ?? sessions.first
    }

    /// The accounts whose mail is on screen.
    private var visibleSessions: [AccountSession] {
        isShowingAllInboxes ? sessions : selectedSession.map { [$0] } ?? []
    }

    /// Shows what is saved for the current folder, then asks Gmail for anything new, for every account at once.
    func refresh() async {
        outbox.kick()
        await withTaskGroup(of: Void.self) { group in
            for session in sessions {
                let reader = session.reader
                group.addTask {
                    await reader.restoreCachedMailbox()
                    await reader.refresh()
                }
            }
        }
    }

    func restoreCachedMailbox() async {
        for session in sessions { await session.reader.restoreCachedMailbox() }
    }

    func loadMore() async {
        if isSearchActive {
            if !isSearching { await search(pageAfter: true) }
            return
        }
        let filtersUnread = filtersUnread
        await withTaskGroup(of: Void.self) { group in
            for session in visibleSessions where (filtersUnread ? session.reader.nextUnreadPageToken : session.reader.nextPageToken) != nil {
                let reader = session.reader
                group.addTask { await (filtersUnread ? reader.loadMoreUnread() : reader.loadMore()) }
            }
        }
    }

    // MARK: Merged state

    private struct ReaderRevision: Equatable {
        let accountID: String
        let revision: Int
    }

    private struct FolderListCache {
        let revisions: [ReaderRevision]
        let outboxRevision: Int
        let mailbox: Mailbox
        let isGrouped: Bool
        let collapsed: Set<InboxSection>
        let placements: [ConversationKey: InboxSection]
        let filtersUnread: Bool
        let keptRead: Set<ConversationKey>
        let list: MergedList
    }

    /// Queued mail and drafts are never unread, and a search has `is:unread` for this.
    var canFilterUnread: Bool { mailbox != .outbox && mailbox != .drafts && !isSearchActive }
    /// Whether the unread filter is having an effect right now.
    var filtersUnread: Bool { showsOnlyUnread && canFilterUnread }

    /// What the list shows: search results while searching, else the conversations of the accounts on screen, newest first.
    /// Merging and sorting happen only when an account's conversations actually changed, however often the views read this.
    var list: MergedList { isSearchActive ? searchList : folderList }
    var conversations: [MergedConversation] { list.conversations }
    var conversationKeys: [ConversationKey] { list.keys }
    var searchResults: [MergedConversation] { searchList.conversations }

    private var folderList: MergedList {
        let visible = visibleSessions
        let revisions = visible.map { ReaderRevision(accountID: $0.id, revision: $0.reader.conversationsRevision) }
        let outboxRevision = mailbox == .outbox ? outbox.revision : 0
        let isGrouped = usesPriorityInbox && mailbox == .inbox
        let filtersUnread = filtersUnread
        let keptRead = filtersUnread ? heldConversations : []
        if let cache = folderListCache, cache.revisions == revisions, cache.outboxRevision == outboxRevision, cache.mailbox == mailbox,
           cache.isGrouped == isGrouped, cache.collapsed == collapsedSections, cache.filtersUnread == filtersUnread, cache.keptRead == keptRead,
           !isGrouped || cache.placements == placements(in: cache.list) {
            return cache.list
        }
        var merged: [MergedConversation]
        if mailbox == .outbox {
            merged = outbox.items.compactMap { item in
                visible.first { $0.id == item.accountID }.map { MergedConversation(key: ConversationKey(accountID: $0.id, threadID: item.id), conversation: outboxConversation(item, from: $0)) }
            }
            .sorted { $0.conversation.latestDate > $1.conversation.latestDate }
        } else {
            merged = visible.flatMap { session in
                session.reader.conversations.map {
                    MergedConversation(key: ConversationKey(accountID: session.id, threadID: $0.id), conversation: $0)
                }
            }
            .sorted { $0.conversation.latestDate > $1.conversation.latestDate }
        }
        if filtersUnread { merged.removeAll { !$0.conversation.isUnread && !keptRead.contains($0.key) } }
        var list = MergedList(merged)
        var placements: [ConversationKey: InboxSection] = [:]
        if isGrouped {
            placements = self.placements(in: list)
            list = MergedList(grouping: merged, collapsed: collapsedSections, placements: placements)
        }
        folderListCache = FolderListCache(revisions: revisions, outboxRevision: outboxRevision, mailbox: mailbox, isGrouped: isGrouped,
                                          collapsed: collapsedSections, placements: placements,
                                          filtersUnread: filtersUnread, keptRead: keptRead, list: list)
        return list
    }

    /// The held conversations that would be in another section by now. Usually none, so that selecting doesn't rebuild the list.
    private func placements(in list: MergedList) -> [ConversationKey: InboxSection] {
        heldSections.filter { key, section in
            list[key].map { InboxSection($0.conversation) != section } ?? false
        }
    }

    /// Keeps the selected conversations in the list until they are no longer selected, and in their sections for longer:
    /// moving on to the next one doesn't rearrange the list, much as in Gmail.
    func holdInPlace(_ keys: Set<ConversationKey>) {
        if keys != heldConversations { heldConversations = keys }
        var held = heldSections
        for key in keys where held[key] == nil {
            held[key] = folderList[key].map { InboxSection($0.conversation) }
        }
        if held != heldSections { heldSections = held }
    }

    /// Lets the conversations opened earlier move to the sections they fit now. The selected ones stay put.
    /// For moments when the list moving is no surprise: leaving the folder, getting new mail, or looking away from the window.
    func settleSections() {
        let settled = heldSections.filter { heldConversations.contains($0.key) }
        if settled.count != heldSections.count { heldSections = settled }
    }

    /// The section a conversation is shown in. One kept in place may fit another by now.
    func section(of key: ConversationKey) -> InboxSection? {
        list[key].map { heldSections[key] ?? InboxSection($0.conversation) }
    }

    /// Collapses a section, or expands it again. Its conversations leave the selection, as they can't be seen.
    func toggleSection(_ section: InboxSection) {
        if collapsedSections.remove(section) == nil { collapsedSections.insert(section) }
        preferences?.set(collapsedSections.map(\.rawValue).sorted(), forKey: SettingsKey.collapsedInboxSections)
    }

    /// A queued message shown like a conversation of one message. Its preview says where it stands.
    private func outboxConversation(_ item: OutboxItem, from session: AccountSession) -> GmailConversation {
        let status: String
        switch item.state {
        case .sending: status = String(localized: "Sending…")
        case .failed: status = String(localized: "Not sent: \(item.lastError ?? "")")
        case .queued:
            status = item.lastError.map { String(localized: "Waiting to retry: \($0)") } ?? String(localized: "Waiting to be sent")
        }
        let html = item.html.map(Self.htmlDocument)
        return GmailConversation(id: item.id, subject: item.subject, messages: [
            GmailMessage(id: item.id, senderName: session.email, senderEmail: session.email, recipient: item.recipient, cc: item.cc,
                         date: item.createdAt, snippet: status, body: item.body, htmlBody: html,
                         attachments: item.attachments.enumerated().map {
                             MailAttachment(messageID: item.id, partID: String($0.offset), attachmentID: "", filename: $0.element.filename, mimeType: "", size: 0)
                         },
                         labelIDs: ["OUTBOX"])
        ])
    }

    // MARK: Search

    var isSearchActive: Bool { !searchQuery.isEmpty }

    /// Switches the list to search mode (or back) right away. `performSearch` then fetches the results.
    func setSearch(_ text: String, scope: SearchScope) {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query != searchQuery || scope != searchScope else { return }
        searchGeneration.advance()
        searchQuery = query
        searchScope = scope
        searchError = nil
        isSearching = !query.isEmpty
        isLoadingMoreSearchResults = false
        if query.isEmpty { searchList = MergedList(); searchTokens = [:] }
        searchVersion += 1
    }

    /// Asks the accounts on screen for the first page of results. Results appear as each account answers.
    func performSearch() async { await search(pageAfter: false) }

    private func search(pageAfter: Bool) async {
        let query = searchQuery
        guard !query.isEmpty else { return }
        let generation = searchGeneration
        let folder: Mailbox? = searchScope == .folder ? mailbox : nil
        let targets = visibleSessions.filter { $0.reader.canSearch && (!pageAfter || searchTokens[$0.id] != nil) }
        isSearching = true
        isLoadingMoreSearchResults = pageAfter
        defer {
            if searchGeneration == generation {
                isSearching = false
                isLoadingMoreSearchResults = false
            }
        }
        searchError = nil
        var collected = pageAfter ? searchResults : []
        var failures: [String] = []
        if !pageAfter { searchTokens = [:] }
        await withTaskGroup(of: (String, Result<GmailPage, Error>).self) { group in
            for session in targets {
                let reader = session.reader
                let id = session.id
                let token = pageAfter ? searchTokens[id] : nil
                group.addTask {
                    do { return (id, .success(try await reader.search(query, in: folder, pageToken: token))) }
                    catch { return (id, .failure(error)) }
                }
            }
            for await (id, result) in group {
                guard searchGeneration == generation, !Task.isCancelled else { group.cancelAll(); return }
                switch result {
                case .success(let page):
                    searchTokens[id] = page.nextPageToken
                    let known = Set(collected.map(\.key))
                    collected += page.conversations
                        .map { MergedConversation(key: ConversationKey(accountID: id, threadID: $0.id), conversation: $0) }
                        .filter { !known.contains($0.key) }
                    collected.sort { $0.conversation.latestDate > $1.conversation.latestDate }
                    searchList = MergedList(collected)
                    searchVersion += 1
                case .failure(let error):
                    if !(error is CancellationError) { failures.append(error.localizedDescription) }
                }
            }
        }
        guard searchGeneration == generation, !Task.isCancelled else { return }
        if pageAfter == false, targets.isEmpty { searchList = MergedList() }
        searchError = failures.first
    }

    private func updateSearchResult(_ key: ConversationKey, _ change: (GmailConversation) -> GmailConversation) {
        guard let current = searchList[key] else { return }
        searchList = MergedList(searchResults.map {
            $0.key == key ? MergedConversation(key: key, conversation: change(current.conversation)) : $0
        })
        searchVersion += 1
    }

    private func removeSearchResult(_ key: ConversationKey) {
        guard searchList[key] != nil else { return }
        withAnimation(.easeInOut(duration: 0.25)) {
            searchList = MergedList(searchResults.filter { $0.key != key })
            searchVersion += 1
        }
    }

    private func restoreSearchResult(_ removed: RemovedConversation) {
        guard isSearchActive, searchGeneration == removed.searchGeneration, searchList[removed.key] == nil else { return }
        withAnimation(.easeInOut(duration: 0.25)) {
            let restored = MergedConversation(key: removed.key, conversation: removed.conversation)
            searchList = MergedList((searchResults + [restored]).sorted { $0.conversation.latestDate > $1.conversation.latestDate })
            searchVersion += 1
        }
    }

    /// Unread mail across all accounts, for All Inboxes and the Dock badge.
    var unreadInboxCount: Int? {
        let counts = sessions.compactMap(\.reader.unreadInboxCount)
        return counts.isEmpty ? nil : counts.reduce(0, +)
    }

    /// The selected account's unread mail, for the badge next to the Inbox folder.
    var selectedUnreadInboxCount: Int? { selectedSession?.reader.unreadInboxCount }

    /// The selected account's drafts, for the badge next to the Drafts folder.
    var draftCount: Int { selectedSession?.reader.draftCount ?? 0 }

    /// The selected account's messages waiting to be sent or that could not be, for the badge next to the Outbox folder.
    var outboxCount: Int {
        guard let id = selectedSession?.id else { return 0 }
        return outbox.items.filter { $0.accountID == id }.count
    }

    var isLoadingMailbox: Bool { isSearchActive ? isSearching : visibleSessions.contains { $0.reader.isLoadingMailbox } }
    var isLoadingMore: Bool { isSearchActive ? isLoadingMoreSearchResults : visibleSessions.contains { $0.reader.isLoadingMore } }
    var isRestoringCache: Bool { visibleSessions.contains { $0.reader.isRestoringCache } }
    var showingCachedMail: Bool { !isSearchActive && visibleSessions.contains { $0.reader.showingCachedMail } }
    var hasMorePages: Bool {
        if isSearchActive { return !searchTokens.isEmpty }
        if filtersUnread { return visibleSessions.contains { $0.reader.nextUnreadPageToken != nil } }
        return visibleSessions.contains { $0.reader.nextPageToken != nil }
    }
    var lastRefreshed: Date? { visibleSessions.compactMap(\.reader.lastRefreshed).min() }
    var mailboxVersion: Int { sessions.reduce(searchVersion) { $0 + $1.reader.mailboxVersion } }
    var loadedCount: Int { list.count }
    var hasMultipleAccounts: Bool { sessions.count > 1 }

    var sendingAccounts: [SendingAccount] {
        sessions.filter { $0.reader.canSend && !isDisconnected($0.id) }.map { SendingAccount(id: $0.id, email: $0.email) }
    }

    /// Where new messages come from unless the person picks another account:
    /// the account on screen, or the default one when looking at All Inboxes.
    var defaultSendingAccount: SendingAccount? {
        let candidates = sendingAccounts
        if !isShowingAllInboxes, let selected = candidates.first(where: { $0.id == selectedSession?.id }) { return selected }
        return candidates.first { $0.id == accounts.defaultAccount?.id } ?? candidates.first
    }

    /// Address suggestions for the composer, from the mail of the account the message goes out from.
    func contacts(matching query: String, accountID: String?) async -> [ContactSuggestion] {
        guard let id = accountID ?? defaultSendingAccount?.id, let session = session(for: id) else { return [] }
        return await session.reader.contacts(matching: query, excluding: session.email)
    }

    /// The signature to put under a message sent from this account, cleaned of anything that could run.
    func signature(for accountID: String?) async -> String? {
        guard let id = accountID ?? defaultSendingAccount?.id, let html = await session(for: id)?.reader.signature() else { return nil }
        return HTMLText.stripActiveContent(html)
    }

    /// A local copy of the attachment, downloaded the first time it is needed.
    func attachmentFile(_ attachment: MailAttachment, accountID: String) async throws -> URL {
        // Attachments of queued mail are already on disk.
        if let item = outbox.item(attachment.messageID), let index = Int(attachment.partID) {
            let urls = await outbox.attachmentURLs(for: item)
            if urls.indices.contains(index) { return urls[index] }
        }
        guard let reader = session(for: accountID)?.reader, reader.canLoadAttachments else { throw GmailError.permissionRequired }
        let url = AttachmentFiles.url(for: attachment, accountID: accountID)
        if AttachmentFiles.exists(at: url) { return url }
        Log.attachments.info("Downloading attachment of \(attachment.size, privacy: .public) bytes, \(attachment.mimeType, privacy: .public)")
        do {
            try await AttachmentFiles.store(try await reader.attachmentData(attachment), at: url)
        } catch {
            Log.attachments.error("Attachment download failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
        return url
    }

    /// An image embedded in a message. It is kept on disk, so the message shows it offline from then on.
    func embeddedImage(contentID: String, messageID: String, accountID: String) async throws -> Data {
        let url = AttachmentFiles.embeddedImageURL(contentID: contentID, messageID: messageID, accountID: accountID)
        if let saved = await AttachmentFiles.read(url) { return saved }
        guard let reader = session(for: accountID)?.reader, reader.canLoadAttachments else { throw GmailError.permissionRequired }
        do {
            let data = try await reader.embeddedImageData(contentID: contentID, messageID: messageID)
            // The message can still show an image that could not be saved.
            try? await AttachmentFiles.store(data, at: url)
            return data
        } catch {
            if !Task.isCancelled { Log.attachments.error("Embedded image download failed: \(error.localizedDescription, privacy: .public)") }
            throw error
        }
    }

    func email(for accountID: String) -> String? { session(for: accountID)?.email }

    func calendarData(_ source: CalendarSource, messageID: String, key: ConversationKey) async throws -> Data {
        if let data = source.data { return data }
        if let attachment = source.attachment {
            guard attachment.size <= CalendarSource.maximumBytes else { throw CalendarInvitationError.unsupported }
            return try await CalendarSource.readFile(attachmentFile(attachment, accountID: key.accountID))
        }
        // Older cached bodies may only have gained the calendar MIME shape on a metadata refresh.
        guard let reader = session(for: key.accountID)?.reader else { throw GmailError.signInRequired }
        return try await reader.calendarData(partID: source.partID, messageID: messageID, threadID: key.threadID)
    }

    func calendarStatus(for invitation: CalendarInvitation, accountID: String) async throws -> GoogleCalendarStatus? {
        guard accounts.hasCalendarAccess(accountID) else { throw GoogleCalendarError.permissionRequired }
        guard let session = session(for: accountID), !isDisconnected(accountID) else { throw GmailError.signInRequired }
        let status = try await session.reader.calendarStatus(for: invitation)
        guard self.session(for: accountID) === session else { throw CancellationError() }
        return status
    }

    func sendCalendarResponse(_ response: CalendarInvitation.Response, to invitation: CalendarInvitation,
                              key: ConversationKey) async throws {
        guard let session = session(for: key.accountID), !isDisconnected(key.accountID) else { throw GmailError.signInRequired }
        let receipt = CalendarResponseKey(accountID: key.accountID, invitation: invitation)
        guard !calendarRepliesInFlight.contains(receipt) else { throw CalendarInvitationError.cannotRespond }
        let message = try ICalendarReply.message(for: invitation, response: response, email: session.email)
        calendarRepliesInFlight.insert(receipt)
        defer { calendarRepliesInFlight.remove(receipt) }
        // Send directly: only show success after Gmail accepts the scheduling reply.
        try await session.reader.send(message)
        guard self.session(for: key.accountID) === session else { return }
        calendarResponses[receipt] = response
    }

    private func isDisconnected(_ id: String) -> Bool {
        accounts.accounts.first { $0.id == id }?.needsReconnect ?? true
    }

    /// Problems to show above the list, each labelled with its account once there is more than one.
    var notices: [HubNotice] {
        var notices: [HubNotice] = []
        if let storageError { notices.append(HubNotice(id: "storage", message: storageError)) }
        // Accounts can be added from the sidebar, where there is no room to say why it failed.
        if let accountError = accounts.error { notices.append(HubNotice(id: "accounts", message: accountError, isError: true)) }
        for session in sessions {
            let label: (String) -> String = { self.hasMultipleAccounts ? "\(session.email): \($0)" : $0 }
            if isDisconnected(session.id) {
                notices.append(HubNotice(
                    id: "reconnect-\(session.id)",
                    message: String(localized: "Postie can no longer sync \(session.email). Sign in again to update it; downloaded messages can still be read."),
                    fix: accounts.configurationIssue == nil ? .reconnect(accountID: session.id) : nil
                ))
            }
            if let cacheError = session.reader.cacheError {
                notices.append(HubNotice(id: "cache-\(session.id)", message: label(cacheError)))
            }
            if let error = session.reader.mailboxError, !isDisconnected(session.id) {
                notices.append(HubNotice(id: "error-\(session.id)", message: label(error), isError: true, fix: .retry))
            }
        }
        if let searchError, isSearchActive {
            notices.append(HubNotice(id: "search", message: searchError, isError: true, fix: .retry))
        }
        return notices
    }

    // MARK: One conversation

    /// What a notification asked to show: one of an account's conversations, or just its Inbox.
    struct RevealRequest: Equatable {
        let accountID: String
        let threadID: String?
    }

    /// Asks the mail window to show a conversation, as clicking a notification does.
    func reveal(accountID: String, threadID: String?) {
        revealRequest = RevealRequest(accountID: accountID, threadID: threadID)
    }

    /// Hands the request to the window that will show it, so it isn't shown again when another window opens.
    func takeRevealRequest() -> RevealRequest? {
        defer { revealRequest = nil }
        return revealRequest
    }

    private func session(for accountID: String) -> AccountSession? {
        sessions.first { $0.id == accountID }
    }

    func conversation(for key: ConversationKey) -> GmailConversation? {
        searchResult(key) ?? folderList[key]?.conversation
    }

    /// The fully loaded conversation, once its owner has opened it.
    func openConversation(for key: ConversationKey?) -> GmailConversation? {
        if mailbox == .outbox, !isSearchActive { return key.flatMap { folderList[$0]?.conversation } }
        guard let key, let selected = session(for: key.accountID)?.reader.selectedConversation,
              selected.id == key.threadID else { return nil }
        return selected
    }

    func labelNames(for accountID: String) -> [String: String] {
        session(for: accountID)?.reader.labelNames ?? [:]
    }

    func isLoadingConversation(_ key: ConversationKey?) -> Bool {
        key.flatMap { session(for: $0.accountID)?.reader.isLoadingConversation } ?? false
    }

    func conversationError(_ key: ConversationKey?) -> String? {
        key.flatMap { session(for: $0.accountID)?.reader.conversationError }
    }

    func canModifyLabels(_ key: ConversationKey?) -> Bool {
        if mailbox == .outbox, !isSearchActive { return false }
        return key.flatMap { session(for: $0.accountID)?.reader.canModifyLabels } ?? false
    }

    /// Search results come from any folder, so what can be done depends on the thread's own labels.
    private func searchResult(_ key: ConversationKey?) -> GmailConversation? {
        guard isSearchActive, let key else { return nil }
        return searchList[key]?.conversation
    }

    func canArchive(_ key: ConversationKey?) -> Bool {
        guard let key else { return false }
        if isSearchActive {
            return searchResult(key)?.labelIDs.contains("INBOX") == true && canModifyLabels(key)
        }
        // A label or Starred holds conversations from anywhere, and not all of them are in the Inbox to be archived.
        if mailbox.holdsMailFromAnyFolder {
            return folderList[key]?.conversation.labelIDs.contains("INBOX") == true && canModifyLabels(key)
        }
        return mailbox != .drafts && mailbox != .outbox && session(for: key.accountID)?.reader.canArchive ?? false
    }

    func canTrash(_ key: ConversationKey?) -> Bool {
        guard let key else { return false }
        if isSearchActive {
            guard let labels = searchResult(key)?.labelIDs else { return false }
            return !labels.contains("TRASH") && canModifyLabels(key)
        }
        return session(for: key.accountID)?.reader.canTrash ?? false
    }

    /// Opens a conversation in its account and closes whatever another account had open.
    func select(_ key: ConversationKey?) async {
        let queued = mailbox == .outbox && !isSearchActive
        for session in sessions where queued || session.id != key?.accountID { await session.reader.select(nil) }
        // Queued mail is not in Gmail yet: there is nothing to load.
        guard !queued, let key, let session = session(for: key.accountID) else { return }
        await session.reader.select(key.threadID)
    }

    /// `anyFolder` is for changing a conversation that may no longer be in the folder on screen.
    @discardableResult
    func archive(_ key: ConversationKey, anyFolder: Bool = false, refreshing: Bool = true, onRemoved: () -> Void = {}) async -> Bool {
        let generation = searchGeneration
        return await session(for: key.accountID)?.reader.archive(key.threadID, fromAnyFolder: anyFolder || isSearchActive, refreshing: refreshing) {
            if self.searchGeneration == generation { self.removeSearchResult(key) }
            onRemoved()
        } ?? false
    }

    @discardableResult
    func trash(_ key: ConversationKey, anyFolder: Bool = false, refreshing: Bool = true, onRemoved: () -> Void = {}) async -> Bool {
        let generation = searchGeneration
        return await session(for: key.accountID)?.reader.trash(key.threadID, fromAnyFolder: anyFolder || isSearchActive, refreshing: refreshing) {
            if self.searchGeneration == generation { self.removeSearchResult(key) }
            onRemoved()
        } ?? false
    }

    /// Runs the work for each item, a few at a time. The results come back in the order they finished.
    private func inBatches<Item: Sendable, Result: Sendable>(
        _ items: [Item], _ work: @escaping @MainActor @Sendable (Item) async -> Result
    ) async -> [Result] {
        await withTaskGroup(of: Result.self) { group in
            var results: [Result] = []
            for (index, item) in items.enumerated() {
                if index >= 4, let result = await group.next() { results.append(result) }
                group.addTask { await work(item) }
            }
            for await result in group { results.append(result) }
            return results
        }
    }

    /// Archives or trashes conversations, leaving the follow-up to `refresh(after:succeeded:)`.
    /// `onRemoved` runs as each row goes. Returns the conversations that were removed.
    func remove(_ keys: [ConversationKey], archiving: Bool, anyFolder: Bool = false,
                onRemoved: @escaping @MainActor @Sendable () -> Void) async -> [ConversationKey] {
        await inBatches(keys) { key in
            let removed = archiving
                ? await self.archive(key, anyFolder: anyFolder, refreshing: false) { onRemoved() }
                : await self.trash(key, anyFolder: anyFolder, refreshing: false) { onRemoved() }
            return removed ? key : nil
        }.compactMap(\.self)
    }

    /// Whether removing the selection could be taken back. In Drafts, Trash deletes the drafts for good.
    func canUndoRemoval(archiving: Bool) -> Bool {
        archiving || isSearchActive || mailbox != .drafts
    }

    /// What it takes to put these conversations back later. To be read before removing them.
    func removedConversations(_ keys: [ConversationKey]) -> [RemovedConversation] {
        keys.compactMap { key in
            conversation(for: key).map { RemovedConversation(key: key, conversation: $0, searchGeneration: searchGeneration) }
        }
    }

    /// Takes back an archive or a trash, leaving the follow-up to `refresh(after:succeeded:)`. Returns the conversations now back.
    func restore(_ removed: [RemovedConversation], archived: Bool) async -> [ConversationKey] {
        await inBatches(removed) { item in
            guard let reader = self.session(for: item.key.accountID)?.reader,
                  await reader.restore(item.conversation, archived: archived) else { return nil }
            self.restoreSearchResult(item)
            return item.key
        }.compactMap(\.self)
    }

    /// Brings each account of the changed conversations up to date once, keeping why Gmail refused any of them.
    func refresh(after keys: [ConversationKey], succeeded: [ConversationKey]) async {
        let refusedAccounts = Set(Set(keys).subtracting(succeeded).map(\.accountID))
        for accountID in Set(keys.map(\.accountID)) {
            await session(for: accountID)?.reader.refresh(keepingError: refusedAccounts.contains(accountID))
        }
    }

    /// A conversation with all its bodies, without opening it.
    func fullConversation(_ key: ConversationKey) async throws -> GmailConversation {
        guard let reader = session(for: key.accountID)?.reader else { throw GmailError.signInRequired }
        return try await reader.fullConversation(key.threadID)
    }

    @discardableResult
    func setUnread(_ key: ConversationKey, _ unread: Bool, refreshing: Bool = true) async -> Bool {
        guard let reader = session(for: key.accountID)?.reader,
              await reader.setUnread(key.threadID, unread, refreshing: refreshing) else { return false }
        updateSearchResult(key) { $0.setting("UNREAD", to: unread) }
        return true
    }

    /// Marks conversations read or unread, leaving the follow-up to `refresh(after:succeeded:)`. Returns the ones Gmail changed.
    func setUnread(_ keys: [ConversationKey], _ unread: Bool) async -> [ConversationKey] {
        await inBatches(keys) { key in
            await self.setUnread(key, unread, refreshing: false) ? key : nil
        }.compactMap(\.self)
    }

    @discardableResult
    func setStarred(_ key: ConversationKey, _ starred: Bool, refreshing: Bool = true) async -> Bool {
        guard let reader = session(for: key.accountID)?.reader,
              await reader.setStarred(key.threadID, starred, refreshing: refreshing) else { return false }
        updateSearchResult(key) { $0.setting("STARRED", to: starred) }
        return true
    }

    @discardableResult
    func setImportant(_ key: ConversationKey, _ important: Bool, refreshing: Bool = true) async -> Bool {
        guard let reader = session(for: key.accountID)?.reader,
              await reader.setImportant(key.threadID, important, refreshing: refreshing) else { return false }
        updateSearchResult(key) { $0.setting("IMPORTANT", to: important) }
        return true
    }

    /// Queues the message to be sent from the draft's account and returns at once; the outbox delivers it, and keeps
    /// trying when Gmail cannot be reached. A reply always goes out from the account that received the mail.
    func send(_ draft: ComposeDraft) async throws {
        guard let id = draft.accountID ?? defaultSendingAccount?.id, session(for: id) != nil else { throw GmailError.signInRequired }
        try await outbox.enqueue(draft, accountID: id)
    }

    private func canDeliver(for accountID: String) -> Bool {
        session(for: accountID) != nil && !isDisconnected(accountID)
    }

    /// One attempt to send a queued message.
    private func deliver(_ item: OutboxItem) async throws {
        guard let session = session(for: item.accountID) else { throw GmailError.signInRequired }
        // An earlier attempt may have reached Gmail without the answer getting back.
        if item.attempts > 1, (try? await session.reader.hasMessage(withID: item.messageID)) == true { return }
        let attachments = try await OutgoingAttachments.load(await outbox.attachmentURLs(for: item))
        let message = OutgoingMessage(
            from: session.email, to: item.recipient, cc: item.cc, bcc: item.bcc, subject: item.subject, body: item.body,
            htmlBody: item.html.map(Self.htmlDocument), attachments: attachments, threadID: item.threadID, messageID: item.messageID
        )
        if let draftID = item.draftID {
            do { try await session.reader.sendDraft(message, draftID: draftID) }
            catch GmailError.http(404) { try await session.reader.send(message) }
        } else {
            try await session.reader.send(message)
        }
    }

    // MARK: Outbox

    func retryOutboxItem(_ key: ConversationKey) {
        outbox.retry(key.threadID)
    }

    func deleteOutboxItem(_ key: ConversationKey) async {
        await outbox.remove(key.threadID)
    }

    func canActOnOutboxItem(_ key: ConversationKey?) -> Bool {
        guard mailbox == .outbox, !isSearchActive, let key, let item = outbox.item(key.threadID) else { return false }
        return item.state != .sending
    }

    /// Takes a queued message out of the outbox and back into a draft to edit.
    func editOutboxItem(_ key: ConversationKey) async throws -> ComposeDraft? {
        let folder = URL.cachesDirectory.appending(path: "Postie/OutboxEdit/" + key.threadID, directoryHint: .isDirectory)
        guard let (item, attachments) = try await outbox.take(key.threadID, attachmentsTo: folder) else { return nil }
        return ComposeDraft(
            recipient: item.recipient, cc: item.cc, bcc: item.bcc, subject: item.subject, body: item.body, html: item.html,
            attachments: attachments, gmailThreadID: item.threadID, gmailDraftID: item.draftID, accountID: item.accountID, kind: item.kind
        )
    }

    private func outgoing(_ draft: ComposeDraft) async throws -> (AccountSession, OutgoingMessage) {
        guard let id = draft.accountID ?? defaultSendingAccount?.id, let session = session(for: id) else {
            throw GmailError.signInRequired
        }
        let attachments = try await OutgoingAttachments.load(draft.attachments)
        return (session, OutgoingMessage(
            from: session.email,
            to: draft.recipient.trimmingCharacters(in: .whitespacesAndNewlines),
            cc: draft.cc.trimmingCharacters(in: .whitespacesAndNewlines),
            bcc: draft.bcc.trimmingCharacters(in: .whitespacesAndNewlines),
            subject: draft.subject, body: draft.body, htmlBody: draft.html.map(Self.htmlDocument),
            attachments: attachments, threadID: draft.gmailThreadID
        ))
    }

    // MARK: Drafts

    /// What the composer uses to keep its message in Gmail.
    var draftStorage: DraftStorage {
        DraftStorage(
            save: { [self] in try await saveDraft($0, replacing: $1) },
            delete: { [self] in try await deleteDraft($0) },
            claim: { [self] in openDrafts[$0] = OpenDraftWindow(window: $1) },
            release: { [self] in openDrafts[$0] = nil }
        )
    }

    private struct OpenDraftWindow {
        weak var window: NSWindow?
    }

    /// Saves the message as a draft in its account, replacing the version saved before.
    func saveDraft(_ draft: ComposeDraft, replacing existing: DraftRef?) async throws -> DraftRef {
        // Half-typed addresses stay out of the draft: Gmail would reject the whole thing.
        var draft = draft
        draft.recipient = EmailAddresses.wellFormed(draft.recipient)
        draft.cc = EmailAddresses.wellFormed(draft.cc)
        draft.bcc = EmailAddresses.wellFormed(draft.bcc)
        let (session, message) = try await outgoing(draft)
        var reusable = existing
        if let existing, existing.accountID != session.id {
            // Another account was chosen: the draft moves there.
            try await deleteDraft(existing)
            reusable = nil
        }
        do {
            return DraftRef(accountID: session.id, draftID: try await session.reader.saveDraft(message, draftID: reusable?.draftID).id)
        } catch GmailError.http(404) where reusable != nil {
            // Deleted elsewhere in the meantime, so keep the work as a new draft.
            return DraftRef(accountID: session.id, draftID: try await session.reader.saveDraft(message, draftID: nil).id)
        }
    }

    func deleteDraft(_ ref: DraftRef) async throws {
        guard let reader = session(for: ref.accountID)?.reader else { return }
        try await reader.deleteDraft(id: ref.draftID)
    }

    /// Whether the open conversation has a draft that can be edited.
    func canEditDraft(_ key: ConversationKey?) -> Bool {
        guard let key, mailbox == .drafts, !isSearchActive, let reader = session(for: key.accountID)?.reader, reader.canDraft else { return false }
        return draftMessage(in: key) != nil
    }

    private func draftMessage(in key: ConversationKey) -> GmailMessage? {
        conversation(for: key)?.messages.last { $0.labelIDs.contains("DRAFT") }
    }

    /// The draft of a conversation as a message ready to edit, or nil when its window is already open (and now in front).
    func openDraft(_ key: ConversationKey) async throws -> ComposeDraft? {
        guard let message = draftMessage(in: key), let session = session(for: key.accountID) else { throw GmailError.http(404) }
        let content = try await session.reader.draftContent(forMessage: message.id)
        let ref = DraftRef(accountID: key.accountID, draftID: content.ref.id)
        if let open = openDrafts[ref] {
            if let window = open.window {
                window.makeKeyAndOrderFront(nil)
                return nil
            }
            openDrafts[ref] = nil
        }
        var attachments: [URL] = []
        for attachment in content.attachments {
            attachments.append(try await attachmentFile(attachment, accountID: key.accountID))
        }
        let text = content.text
        let html = content.html.map(HTMLText.stripActiveContent)
            ?? "<div>" + HTMLText.escape(text).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "<br>") + "</div>"
        var draft = ComposeDraft(
            recipient: content.to, cc: content.cc, bcc: content.bcc, subject: content.subject, body: text, html: html,
            attachments: attachments, gmailThreadID: content.isReply ? content.ref.threadID : nil, gmailDraftID: content.ref.id,
            accountID: key.accountID,
            kind: content.isReply ? .reply : content.subject.lowercased().hasPrefix("fwd:") ? .forward : .newMessage
        )
        draft.updatedAt = message.date
        return draft
    }
    /// The editor's markup as a complete document, so the encoding is stated for the reader.
    private static func htmlDocument(_ fragment: String) -> String {
        "<html><head><meta http-equiv=\"Content-Type\" content=\"text/html; charset=UTF-8\"></head><body>\(fragment)</body></html>"
    }
}
