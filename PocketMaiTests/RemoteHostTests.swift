import Foundation
import MaiACP
import MaiCore
import XCTest
import Testing

@testable import PocketMai

@MainActor
final class RemoteHostTests: XCTestCase {
  func testTerminalArchivePreservesResumeOffsetAfterMigrationAndCompaction() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let id = UUID()
    let legacyFile = directory.appendingPathComponent(id.uuidString + ".session.json")
    let saved = Data("prompt> ".utf8)
    try JSONSerialization.data(withJSONObject: [
      "remoteID": "shell", "offset": 120, "transcript": saved.base64EncodedString(),
    ]).write(to: legacyFile)

    let archive = RemoteTerminalArchive(id: id, directory: directory)
    let (migrated, replay) = try await archive.load()
    let cursor = try XCTUnwrap(migrated)
    XCTAssertEqual(cursor.remoteID, "shell")
    XCTAssertEqual(cursor.offset, 120)
    XCTAssertEqual(replay, saved)

    // Cross the archive's trim threshold with one long line, then append raw
    // terminal bytes containing an escape sequence and a non-UTF-8 byte.
    let previous = Data(repeating: 65, count: 2 * 1024 * 1024 - saved.count)
    let beforeTail = try await archive.append(previous, after: cursor)
    let tail = Data([27, 91, 109, 255])
    _ = try await archive.append(Data([10]) + tail, after: beforeTail)
    let (reopened, restored) = try await RemoteTerminalArchive(id: id, directory: directory).load()
    XCTAssertEqual(reopened?.remoteID, "shell")
    XCTAssertEqual(reopened?.offset, 120 + previous.count + 1 + tail.count)
    XCTAssertEqual(restored, tail)
  }

  func testOpenCodeCredentialAndBackendPersistWithoutLosingChatsOnReimport() async throws {
    let url = try XCTUnwrap(URL(string: "https://worker.opentunnel.xyz"))
    try await withStore([], removeCredentials: true) { store, file in
      let profile = try OpenCodeConnection(url: url, token: "opencode-session")
      let id = try await store.add(profile)
      XCTAssertEqual(store.host(id)?.backend, .openCode)
      XCTAssertEqual(store.host(id)?.requiresApproval, false)
      XCTAssertNotEqual(store.host(id)?.agentAccess, true)
      try await store.setAgentAccess(true, for: id)
      XCTAssertTrue(store.folders(for: try XCTUnwrap(store.host(id))).isEmpty)
      let chat = RemoteAgentConversation(cwd: "/work", title: "Work chat")
      store.update(id, conversation: chat)
      store.toggleFolderPin(hostID: id, cwd: "/work")
      store.toggleConversationPin(hostID: id, conversationID: chat.id)
      let replacement = try OpenCodeConnection(
        name: "Workstation", url: url, token: "refreshed-session")
      let replacementID = try await store.add(replacement)
      XCTAssertEqual(replacementID, id)
      let reloaded = RemoteAgentStore(file: file)
      let host = try XCTUnwrap(reloaded.host(id))
      XCTAssertEqual(host.backend, .openCode)
      XCTAssertEqual(host.name, "Workstation")
      XCTAssertEqual(host.agentAccess, true)
      try await reloaded.setAgentAccess(false, for: id)
      XCTAssertEqual(RemoteAgentStore(file: file).host(id)?.agentAccess, false)
      XCTAssertEqual(host.pinnedFolderPaths, ["/work"])
      XCTAssertEqual(host.pinnedConversationIDs, [chat.id])
      let credential = try await reloaded.connectionToken(for: id)
      XCTAssertEqual(credential, "refreshed-session")
      XCTAssertEqual(reloaded.conversations(for: host).first?.id, chat.id)
      XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("refreshed-session"))
      XCTAssertTrue(try host.makeClient(token: "test", cwd: "/work") is OpenCodeClient)
    }
  }

  func testRemoteLandingDraftSurvivesDiscoveryAndOnlyPersistsWhenUsed() throws {
    let original = RemoteAgentBookmark(
      name: "Worker", url: try XCTUnwrap(URL(string: "https://worker.example")), cwd: "",
      backend: .openCode)
    try withStore([original]) { store, _ in
      let hosts = HostNavigationStore(remotes: store)
      hosts.selectHost(original.id, isOffline: true)
      let draft = try XCTUnwrap(hosts.selectedConversation)
      XCTAssertNil(draft.sessionID)
      XCTAssertFalse(RemoteAgentChat(bookmark: original, conversation: draft, store: store).canSubmit)
      XCTAssertTrue(store.host(original.id)?.conversations?.isEmpty == true)

      // Discovery supplies OpenCode's project after the composer is already visible.
      hosts.selectFolder("/work", preservingDraft: true)
      XCTAssertEqual(hosts.selectedConversation?.id, draft.id)
      XCTAssertEqual(hosts.selectedConversation?.cwd, "/work")
      let unused = try XCTUnwrap(hosts.newConversation())
      XCTAssertNotEqual(unused.id, draft.id)
      XCTAssertTrue(RemoteAgentChat(bookmark: original, conversation: unused, store: store).canSubmit)
      RemoteAgentChat(bookmark: original, conversation: draft, store: store).disconnect()
      XCTAssertEqual(hosts.conversations.map(\.id), [unused.id])
      XCTAssertTrue(store.host(original.id)?.conversations?.isEmpty == true)

      var started = unused
      started.sessionID = "new-session"
      started.messages = [.init(role: "user", text: "Hello")]
      store.update(original.id, conversation: started)
      XCTAssertEqual(hosts.selectedConversation?.id, unused.id)
      XCTAssertEqual(hosts.selectedConversation?.messages.first?.text, "Hello")
      XCTAssertEqual(store.host(original.id)?.conversations?.count, 1)
      hosts.selectHost(nil, isOffline: true)
      XCTAssertNil(hosts.selectedConversation)
    }
  }

  func testRemoteHistoryRemovesAbandonedDraftsFromDisk() async throws {
    let abandoned = RemoteAgentConversation(cwd: "/work")
    let checkpoint = RemoteAgentConversation(cwd: "/work", sessionID: "empty")
    let selected = RemoteAgentConversation(cwd: "/work", sessionID: "selected")
    let unsent = RemoteAgentConversation(cwd: "/work", unsentMessages: [
      .init(message: .init(role: "user", text: "Send me later")),
    ])
    var snapshot = ACPWorkspaceSnapshot(sessions: [
      .init(sessionID: "empty", cwd: "/work", title: AgentChat.placeholderTitle),
      .init(sessionID: "older-empty", cwd: "/work", title: AgentChat.placeholderTitle),
      .init(sessionID: "active-history", cwd: "/work", title: AgentChat.placeholderTitle,
        isPinned: false, isArchived: false),
    ])
    snapshot.canOrganizeSessions = true
    let original = RemoteAgentBookmark(
      name: "Worker", url: try XCTUnwrap(URL(string: "wss://worker.example/acp")), cwd: "/work",
      conversations: [abandoned, checkpoint, selected, unsent], workspace: snapshot)
    let preferencesName = "remote-drafts-\(UUID())"
    let preferences = try XCTUnwrap(UserDefaults(suiteName: preferencesName))
    defer { preferences.removePersistentDomain(forName: preferencesName) }
    preferences.set(original.id.uuidString, forKey: "remote.selectedHost")
    preferences.set(selected.id.uuidString, forKey: "remote.selectedConversation")
    try await withStore([original]) { store, file in
      let hosts = HostNavigationStore(remotes: store, preferences: preferences)
      await store.flushPersistence()
      let cleaned = try XCTUnwrap(RemoteAgentStore(file: file).host(original.id))
      XCTAssertEqual(Set(cleaned.conversations?.map(\.id) ?? []), [selected.id, unsent.id])
      XCTAssertEqual(cleaned.workspace?.sessions.map(\.sessionID), ["active-history"])

      await store.updateWorkspace(original.id, snapshot: snapshot)
      let existing = try XCTUnwrap(hosts.conversations.first { $0.sessionID == "active-history" })
      XCTAssertEqual(Set(hosts.conversations.map(\.id)), [selected.id, unsent.id, existing.id])
      XCTAssertEqual(Set(hosts.recentConversations.map(\.id)), [unsent.id, existing.id])

      hosts.selectConversation(existing.id)
      RemoteAgentChat(bookmark: original, conversation: selected, store: store).disconnect()
      let next = try XCTUnwrap(hosts.newConversation())
      XCTAssertEqual(Set(hosts.conversations.map(\.id)), [next.id, unsent.id, existing.id])
      await store.flushPersistence()
      let reloaded = try XCTUnwrap(RemoteAgentStore(file: file).host(original.id))
      XCTAssertEqual(Set(reloaded.conversations?.map(\.id) ?? []), [unsent.id, existing.id])
    }
  }

  func testRemoteLandingRecentsStayOnHostAndOpenTheirOwnFolder() throws {
    let chats = (1...4).map { index in
      RemoteAgentConversation(
        cwd: "/project/\(index)", sessionID: "session-\(index)", title: "Chat \(index)",
        updatedAt: Date(timeIntervalSince1970: Double(index)))
    }
    let first = RemoteAgentBookmark(
      name: "First", url: try XCTUnwrap(URL(string: "wss://first.example/acp")), cwd: "/work",
      conversations: chats + [RemoteAgentConversation(cwd: "/work")])
    let second = RemoteAgentBookmark(
      name: "Second", url: try XCTUnwrap(URL(string: "https://second.example")), cwd: "/other",
      conversations: [.init(cwd: "/other", sessionID: "other-session", title: "Other chat")],
      backend: .openCode)
    try withStore([first, second]) { store, _ in
      let hosts = HostNavigationStore(remotes: store)
      hosts.selectHost(first.id, isOffline: true)
      XCTAssertEqual(hosts.recentConversations.map(\.id), Array(chats.suffix(3)).map(\.id))
      hosts.selectConversation(chats[2].id)
      XCTAssertEqual(hosts.selectedFolderID, chats[2].cwd)
      XCTAssertEqual(hosts.selectedConversation?.sessionID, chats[2].sessionID)
      hosts.selectHost(second.id, isOffline: true)
      XCTAssertEqual(hosts.recentConversations.map(\.id), second.conversations?.map(\.id))
      XCTAssertEqual(hosts.selectedConversation?.cwd, "/other")
    }
  }

  func testLegacyHostStillUsesACP() throws {
    let host = RemoteAgentBookmark(
      name: "Legacy", url: try XCTUnwrap(URL(string: "wss://host.example/acp")), cwd: "/work")
    let restored = try JSONDecoder().decode(
      RemoteAgentBookmark.self, from: JSONEncoder().encode(host))
    XCTAssertNil(restored.backend)
    XCTAssertNil(restored.pinnedConversationIDs)
    XCTAssertTrue(try restored.makeClient(token: "test", cwd: "/work") is ACPClient)
  }

  func testHostPinPersistsAndSurvivesReimport() async throws {
    let url = try XCTUnwrap(URL(string: "wss://host.example/acp"))
    try await withStore([], removeCredentials: true) { store, file in
      let id = try await store.add(
        ACPRemoteConnection(name: "Host", url: url, token: "token", cwd: "/work"))
      store.toggleHostPin(id)
      XCTAssertTrue(store.isHostPinned(id))

      let replacementID = try await store.add(
        ACPRemoteConnection(name: "Renamed", url: url, token: "token", cwd: "/work"))
      XCTAssertEqual(replacementID, id)
      XCTAssertTrue(store.isHostPinned(id))

      let reloaded = RemoteAgentStore(file: file)
      XCTAssertTrue(reloaded.isHostPinned(id))
      reloaded.toggleHostPin(id)
      XCTAssertFalse(reloaded.isHostPinned(id))
    }
  }

  func testOpenTunnelProfileImportAndApprovedCredentialPersist() async throws {
    var profile = try ACPRemoteConnection(
      name: "Workstation", url: XCTUnwrap(URL(string: "wss://pmai.tunnel.example/acp")),
      token: "invitation-token", cwd: "/work", connectionProtocol: .opentunnel)
    profile.requiresApproval = true
    let imported = try ACPRemoteConnection.parse(profile.uri())
    try await withStore([], removeCredentials: true) { store, file in
      let id = try await store.add(imported)
      XCTAssertEqual(store.host(id)?.connectionProtocol, .opentunnel)
      XCTAssertEqual(store.host(id)?.url, profile.url)
      XCTAssertEqual(store.host(id)?.requiresApproval, true)
      let invitation = try await store.connectionToken(for: id)
      XCTAssertEqual(invitation, "invitation-token")
      try await store.acceptPairing(XCTUnwrap(store.host(id)), token: "approved-client-token")
      let reloaded = RemoteAgentStore(file: file)
      XCTAssertEqual(reloaded.host(id)?.connectionProtocol, .opentunnel)
      XCTAssertEqual(reloaded.host(id)?.requiresApproval, false)
      let credential = try await reloaded.connectionToken(for: id)
      XCTAssertEqual(credential, "approved-client-token")
      XCTAssertFalse(
        try String(contentsOf: file, encoding: .utf8).contains("approved-client-token"))
    }
  }

  func testForwirohQRRepairsMatchingBookmarkWhenEditingAnotherHost() async throws {
    let url = try XCTUnwrap(URL(string: "forwiroh://\(String(repeating: "a", count: 64))/acp"))
    let chat = RemoteAgentConversation(cwd: "/work", title: "Saved chat")
    let existing = RemoteAgentBookmark(name: "Workstation", url: url, cwd: "/work",
      conversations: [chat], connectionProtocol: .forwiroh)
    let oldGateway = RemoteAgentBookmark(name: "Old gateway",
      url: try XCTUnwrap(URL(string: "wss://host.example/acp")), cwd: "/old")
    var profile = try ACPRemoteConnection(name: "Workstation", url: url,
      token: "invitation-token", cwd: "/work", connectionProtocol: .forwiroh)
    profile.requiresApproval = true
    profile.forwirohInvitation = "forwiroh://pair?data=example"
    let scanned = try ACPRemoteConnection.parse(profile.uri())
    try await withStore([oldGateway, existing], removeCredentials: true) { store, file in
      let repair = try XCTUnwrap(store.forwirohRepairTarget(for: scanned, editing: oldGateway))
      XCTAssertEqual(repair.id, existing.id)
      var approved = scanned
      approved.requiresApproval = false
      approved.forwirohInvitation = nil
      approved.token = "approved-token"
      do {
        _ = try await store.add(approved, replacing: oldGateway.id)
        XCTFail("Editing another host must not create a duplicate gateway URL")
      } catch is JSONRPCError {}
      let repairedID = try await store.add(approved, replacing: repair.id)
      XCTAssertEqual(repairedID, existing.id)

      let reloaded = RemoteAgentStore(file: file)
      XCTAssertEqual(reloaded.host(oldGateway.id)?.url, oldGateway.url)
      XCTAssertEqual(reloaded.host(existing.id)?.conversations?.map(\.id), [chat.id])
      let credential = try await reloaded.connectionToken(for: existing.id)
      XCTAssertEqual(credential, "approved-token")
    }
  }

  func testSidebarFilteringMatchesNamesPathsAndMessageContentsInPlace() {
    XCTAssertTrue(SidebarSearch.matches("  cAFE  ", in: ["Café project", "/work/one"]))
    XCTAssertTrue(SidebarSearch.matches("/work/one", in: ["Project", "/work/one"]))
    XCTAssertTrue(SidebarSearch.matches("answer", in: ["Unrelated title", "Cached answer text"]))
    XCTAssertTrue(SidebarSearch.matches(" \n ", in: []))
    XCTAssertFalse(SidebarSearch.matches("missing", in: ["Title", "Different contents"]))
  }

  func testRemoteConversationPinsPersistOfflineAndStayIsolatedBetweenHostsAndFolders() async throws {
    let oldest = RemoteAgentConversation(
      cwd: "/work", sessionID: "oldest", title: "Oldest", updatedAt: Date(timeIntervalSince1970: 100))
    let newer = RemoteAgentConversation(
      cwd: "/work", sessionID: "newer", title: "Newer", updatedAt: Date(timeIntervalSince1970: 200))
    let newest = RemoteAgentConversation(
      cwd: "/work", title: "Newest", updatedAt: Date(timeIntervalSince1970: 300))
    let elsewhere = RemoteAgentConversation(cwd: "/other", title: "Elsewhere")
    let first = RemoteAgentBookmark(
      name: "ACP", url: try XCTUnwrap(URL(string: "wss://first.example/acp")), cwd: "/work",
      conversations: [oldest, newer, newest, elsewhere])
    let second = RemoteAgentBookmark(
      name: "OpenCode", url: try XCTUnwrap(URL(string: "https://second.example")), cwd: "/work",
      conversations: [oldest, newer, newest], backend: .openCode)
    try await withStore([first, second]) { store, file in
      let hosts = HostNavigationStore(remotes: store)
      hosts.selectHost(first.id, isOffline: true)
      hosts.selectedConversationID = newest.id
      XCTAssertEqual(hosts.conversations.map(\.id), [newest.id, newer.id, oldest.id])
      hosts.toggleConversationPin(oldest.id)
      hosts.toggleConversationPin(newer.id)
      hosts.toggleConversationPin(elsewhere.id)
      XCTAssertTrue(hosts.isConversationPinned(oldest.id))
      XCTAssertEqual(hosts.conversations.map(\.id), [newer.id, oldest.id, newest.id])
      XCTAssertEqual(hosts.selectedConversationID, newest.id)
      XCTAssertEqual(hosts.selectedFolderID, "/work")
      XCTAssertFalse(hosts.loading)
      XCTAssertNil(store.host(first.id)?.revision)
      XCTAssertEqual(
        store.host(first.id)?.conversations?.map(\.updatedAt),
        first.conversations?.map(\.updatedAt))
      hosts.toggleConversationPin(UUID())
      XCTAssertEqual(
        store.host(first.id)?.pinnedConversationIDs, [oldest.id, newer.id, elsewhere.id])

      hosts.selectFolder("/other")
      let folderDraft = try XCTUnwrap(hosts.selectedConversation)
      XCTAssertEqual(Set(hosts.conversations.map(\.id)), [elsewhere.id, folderDraft.id])
      hosts.selectHost(second.id, isOffline: true)
      XCTAssertFalse(hosts.isConversationPinned(oldest.id))
      hosts.toggleConversationPin(newest.id)
      await store.flushPersistence()
      let restored = RemoteAgentStore(file: file)
      XCTAssertEqual(
        restored.host(first.id)?.pinnedConversationIDs,
        [oldest.id, newer.id, elsewhere.id])
      XCTAssertEqual(restored.host(second.id)?.pinnedConversationIDs, [newest.id])
      let navigation = HostNavigationStore(remotes: restored)
      navigation.selectHost(first.id, isOffline: true)
      navigation.selectConversation(newest.id)
      XCTAssertEqual(navigation.conversations.map(\.id), [newer.id, oldest.id, newest.id])
      navigation.toggleConversationPin(oldest.id)
      navigation.toggleConversationPin(elsewhere.id)
      restored.deleteConversation(newer.id, hostID: first.id)
      await restored.flushPersistence()
      let deleted = RemoteAgentStore(file: file)
      XCTAssertNil(deleted.host(first.id)?.pinnedConversationIDs)
      XCTAssertEqual(deleted.host(second.id)?.pinnedConversationIDs, [newest.id])
      XCTAssertEqual(navigation.conversations.map(\.id), [newest.id, oldest.id])
    }
  }

  func testRemoteConversationPinsSurviveDiscoveryReconnectAndActiveChatUpdates() async throws {
    let original = RemoteAgentBookmark(
      name: "Worker", url: try XCTUnwrap(URL(string: "wss://worker.example/acp")), cwd: "/work")
    try await withStore([original]) { store, file in
      let session = ACPSessionInfo(
        sessionID: "opaque-session", cwd: "/work", title: "Original",
        updatedAt: Date(timeIntervalSince1970: 100))
      await store.updateWorkspace(original.id, snapshot: .init(sessions: [session]))
      let host = try XCTUnwrap(store.host(original.id))
      var activeSnapshot = try XCTUnwrap(host.conversations?.first)
      store.toggleConversationPin(hostID: original.id, conversationID: activeSnapshot.id)
      var refreshed = session
      refreshed.title = "Renamed"
      refreshed.updatedAt = Date(timeIntervalSince1970: 200)
      await store.updateWorkspace(original.id, snapshot: .init(sessions: [refreshed]))
      store.reconnect(original.id)
      await store.flushPersistence()
      XCTAssertEqual(store.host(original.id)?.conversations?.first?.id, activeSnapshot.id)
      XCTAssertEqual(store.host(original.id)?.conversations?.first?.title, "Renamed")
      activeSnapshot.messages = [.init(role: "assistant", text: "Streaming response")]
      store.update(original.id, conversation: activeSnapshot)
      await store.flushPersistence()
      XCTAssertEqual(
        RemoteAgentStore(file: file).host(original.id)?.pinnedConversationIDs,
        [activeSnapshot.id])
      store.toggleConversationPin(hostID: original.id, conversationID: activeSnapshot.id)
      store.update(original.id, conversation: activeSnapshot)
      await store.flushPersistence()
      XCTAssertNil(RemoteAgentStore(file: file).host(original.id)?.pinnedConversationIDs)
      XCTAssertEqual(store.host(original.id)?.conversations?.count, 1)
    }
  }

  func testRemoteFolderPinsPersistOfflineAndStayIsolatedBetweenHosts() async throws {
    let folders: [ACPWorkspaceFolder] = [
      .init(cwd: "/one", name: "One"), .init(cwd: "/two", name: "Two"),
      .init(cwd: "/three", name: "Three"),
    ]
    let first = RemoteAgentBookmark(
      name: "ACP", url: try XCTUnwrap(URL(string: "wss://first.example/acp")), cwd: "/one",
      conversations: [.init(cwd: "/two"), .init(cwd: "/three")])
    let second = RemoteAgentBookmark(
      name: "OpenCode", url: try XCTUnwrap(URL(string: "https://second.example")), cwd: "/one",
      workspace: .init(folders: folders), backend: .openCode)
    try await withStore([first, second]) { store, file in
      let hosts = HostNavigationStore(remotes: store)
      hosts.selectHost(first.id, isOffline: true)
      XCTAssertEqual(hosts.folders.map(\.cwd), ["/one", "/two", "/three"])
      XCTAssertFalse(hosts.isFolderPinned("/two"))
      hosts.toggleFolderPin("/two")
      hosts.toggleFolderPin("/three")
      XCTAssertEqual(hosts.folders.map(\.cwd), ["/two", "/three", "/one"])
      XCTAssertTrue(hosts.isFolderPinned("/two"))
      XCTAssertEqual(hosts.selectedFolderID, "/one")
      XCTAssertFalse(hosts.loading)
      XCTAssertNil(store.host(first.id)?.revision)

      hosts.selectHost(second.id, isOffline: true)
      XCTAssertFalse(hosts.isFolderPinned("/two"))
      XCTAssertEqual(hosts.folders.map(\.cwd), ["/one", "/two", "/three"])
      hosts.toggleFolderPin("/three")
      XCTAssertEqual(hosts.folders.map(\.cwd), ["/three", "/one", "/two"])
      await store.flushPersistence()
      let restored = RemoteAgentStore(file: file)
      XCTAssertEqual(restored.host(first.id)?.pinnedFolderPaths, ["/two", "/three"])
      XCTAssertEqual(restored.host(second.id)?.pinnedFolderPaths, ["/three"])
      XCTAssertEqual(
        restored.folders(for: try XCTUnwrap(restored.host(first.id))).map(\.cwd),
        ["/two", "/three", "/one"])
      store.toggleFolderPin(hostID: first.id, cwd: "/two")
      store.toggleFolderPin(hostID: first.id, cwd: "/three")
      await store.flushPersistence()
      let unpinned = RemoteAgentStore(file: file)
      let unpinnedHost = try XCTUnwrap(unpinned.host(first.id))
      XCTAssertNil(unpinnedHost.pinnedFolderPaths)
      XCTAssertEqual(unpinned.folders(for: unpinnedHost).map(\.cwd), ["/one", "/two", "/three"])
      XCTAssertEqual(unpinned.host(second.id)?.pinnedFolderPaths, ["/three"])
    }
  }

  func testFolderSearchOnlyMatchesNames() throws {
    let host = RemoteAgentBookmark(
      name: "Worker", url: try XCTUnwrap(URL(string: "https://worker.example")), cwd: "/work/cafe",
      conversations: [
        .init(
          cwd: "/work/cafe", title: "Café discussion",
          messages: [.init(role: "user", text: "Coffee")])
      ],
      workspace: .init(folders: [
        .init(cwd: "/work/cafe", name: "Notes"), .init(cwd: "/work/project", name: "Café project"),
      ]), backend: .openCode, pinnedFolderPaths: ["/work/cafe"])
    try withStore([host]) { store, _ in
      let navigation = HostNavigationStore(remotes: store)
      navigation.selectHost(host.id, isOffline: true)
      XCTAssertEqual(
        navigation.folders(matching: "  CAFE  ", sortedBy: .name).map(\.cwd), ["/work/project"])
      XCTAssertTrue(navigation.folders(matching: "/work", sortedBy: .name).isEmpty)
      XCTAssertTrue(navigation.folders(matching: "discussion", sortedBy: .name).isEmpty)
      XCTAssertTrue(navigation.folders(matching: "coffee", sortedBy: .name).isEmpty)
      XCTAssertEqual(navigation.folders(matching: "\n ", sortedBy: .name).count, 2)
    }
  }

  func testCachedRemoteFoldersUseTheirPathsWhenNamesAreBlankOrAmbiguous() throws {
    let host = RemoteAgentBookmark(
      name: "Worker", url: try XCTUnwrap(URL(string: "https://worker.example")), cwd: "/work/project",
      workspace: .init(folders: [
        .init(cwd: "/work/project", name: " \n "),
        .init(cwd: "/other/project", name: "project"),
        .init(cwd: "/", name: ""),
        .init(cwd: "/work/notes", name: "Notes"),
      ]), backend: .openCode)
    try withStore([host]) { store, _ in
      let navigation = HostNavigationStore(remotes: store)
      navigation.selectHost(host.id, isOffline: true)
      XCTAssertEqual(
        navigation.folders(matching: "project", sortedBy: .name).map(\.cwd),
        ["/other/project", "/work/project"])
      let cached = try XCTUnwrap(navigation.selectedHost)
      XCTAssertEqual(cached.folderLabel(for: "/work/project"), "/work/project")
      XCTAssertEqual(cached.folderLabel(for: "/other/project"), "/other/project")
      XCTAssertEqual(cached.folderLabel(for: "/work/notes"), "Notes")
      XCTAssertEqual(cached.folderLabel(for: "/"), "/")
    }
  }

  func testAddedRemoteFolderAppearsBeforeFirstChatAndSurvivesRefreshAndReload() async throws {
    let snapshot = ACPWorkspaceSnapshot(folders: [.init(cwd: "/work", name: "Work")])
    let first = RemoteAgentBookmark(
      name: "First", url: try XCTUnwrap(URL(string: "wss://first.example/acp")), cwd: "/work",
      workspace: snapshot)
    let second = RemoteAgentBookmark(
      name: "Second", url: try XCTUnwrap(URL(string: "https://second.example")), cwd: "/work",
      workspace: snapshot, backend: .openCode)
    try await withStore([first, second]) { store, file in
      let hosts = HostNavigationStore(remotes: store)
      hosts.selectHost(first.id, isOffline: true)
      store.addFolder(hostID: first.id, cwd: "/work/new")
      hosts.selectFolder("/work/new")
      XCTAssertEqual(hosts.folders.map(\.cwd), ["/work", "/work/new"])
      let draft = try XCTUnwrap(hosts.selectedConversation)
      XCTAssertEqual(draft.cwd, "/work/new")
      XCTAssertEqual(hosts.conversations.map(\.id), [draft.id])

      store.addFolder(hostID: first.id, cwd: "/work/new")
      // Discovery can still be serving the inventory from before the first chat.
      await store.updateWorkspace(first.id, snapshot: snapshot)
      await store.flushPersistence()
      let restored = RemoteAgentStore(file: file)
      XCTAssertEqual(
        restored.folders(for: try XCTUnwrap(restored.host(first.id))).map(\.cwd),
        ["/work", "/work/new"])
      XCTAssertEqual(
        restored.folders(for: try XCTUnwrap(restored.host(second.id))).map(\.cwd), ["/work"])

      // Once discovered, the server owns the folder's metadata and removal.
      let discovered = ACPWorkspaceFolder(cwd: "/work/new", name: "New Project", icon: "star")
      await store.updateWorkspace(first.id, snapshot: .init(folders: snapshot.folders + [discovered]))
      XCTAssertEqual(hosts.folders.last, discovered)
      await store.updateWorkspace(first.id, snapshot: snapshot)
      XCTAssertEqual(hosts.folders.map(\.cwd), ["/work"])
    }
  }

  func testFolderSortingKeepsPinsFirstAndUnknownDatesLast() throws {
    let early = Date(timeIntervalSince1970: 100)
    let late = Date(timeIntervalSince1970: 200)
    let host = RemoteAgentBookmark(
      name: "Worker", url: try XCTUnwrap(URL(string: "wss://worker.example/acp")), cwd: "/alpha",
      workspace: .init(folders: [
        .init(cwd: "/zeta", name: "Zeta", updatedAt: late),
        .init(cwd: "/alpha", name: "Alpha"),
        .init(cwd: "/project10", name: "Project 10", updatedAt: early),
        .init(cwd: "/project2", name: "Project 2", updatedAt: early),
        .init(cwd: "/beta", name: "Beta"),
        .init(cwd: "/pinned1", name: "First", updatedAt: late),
        .init(cwd: "/pinned2", name: "Second"),
      ]), pinnedFolderPaths: ["/pinned2", "/pinned1"])
    try withStore([host]) { store, _ in
      let navigation = HostNavigationStore(remotes: store)
      navigation.selectHost(host.id, isOffline: true)
      XCTAssertEqual(
        navigation.folders(matching: "", sortedBy: .name).map(\.cwd),
        [
          "/pinned2", "/pinned1", "/alpha", "/beta", "/project2", "/project10", "/zeta",
        ])
      XCTAssertEqual(
        navigation.folders(matching: "", sortedBy: .updated).map(\.cwd),
        [
          "/pinned2", "/pinned1", "/zeta", "/project2", "/project10", "/alpha", "/beta",
        ])
      XCTAssertEqual(
        navigation.folders(matching: "project", sortedBy: .updated).map(\.cwd),
        [
          "/project2", "/project10",
        ])
    }
  }

  func testFolderActivityUsesLatestKnownDatesAcrossRefreshAndReload() async throws {
    let old = Date(timeIntervalSince1970: 100)
    let recent = Date(timeIntervalSince1970: 200)
    let latest = Date(timeIntervalSince1970: 300)
    let snapshot = ACPWorkspaceSnapshot(
      folders: [
        .init(cwd: "/metadata", name: "Metadata", updatedAt: latest),
        .init(cwd: "/session", name: "Session", updatedAt: old),
        .init(cwd: "/cached", name: "Cached", updatedAt: old),
        .init(cwd: "/unknown", name: "Unknown"),
      ],
      sessions: [
        .init(sessionID: "one", cwd: "/metadata", title: "One", updatedAt: old),
        .init(sessionID: "two", cwd: "/session", title: "Two", updatedAt: recent),
        .init(sessionID: "three", cwd: "/cached", title: "Three", updatedAt: recent),
        .init(sessionID: "four", cwd: "/unknown", title: "Four"),
      ])
    let host = RemoteAgentBookmark(
      name: "Worker", url: try XCTUnwrap(URL(string: "wss://worker.example/acp")), cwd: "/metadata",
      conversations: [
        .init(
          cwd: "/cached", sessionID: "three", updatedAt: latest,
          messages: [.init(role: "user", text: "Local update")])
      ], workspace: snapshot)
    try await withStore([host]) { store, file in
      XCTAssertEqual(store.folders(for: host).map(\.updatedAt), [latest, recent, latest, nil])
      await store.updateWorkspace(host.id, snapshot: snapshot)
      await store.updateWorkspace(host.id, snapshot: snapshot)
      await store.flushPersistence()
      let restored = RemoteAgentStore(file: file)
      let saved = try XCTUnwrap(restored.host(host.id))
      XCTAssertEqual(restored.folders(for: saved).map(\.updatedAt), [latest, recent, latest, nil])
      let legacy = try JSONDecoder().decode(
        ACPWorkspaceFolder.self, from: Data(#"{"cwd":"/legacy","name":"Legacy"}"#.utf8))
      XCTAssertNil(legacy.updatedAt)
    }
  }

  func testRemoteFolderPinsKeepTheirOrderAcrossDiscoveryAndReconnect() async throws {
    let original = RemoteAgentBookmark(
      name: "Worker", url: try XCTUnwrap(URL(string: "wss://worker.example/acp")), cwd: "/one",
      workspace: .init(folders: [.init(cwd: "/one", name: "One"), .init(cwd: "/two", name: "Two")]))
    try await withStore([original]) { store, file in
      store.toggleFolderPin(hostID: original.id, cwd: "/two")
      store.toggleFolderPin(hostID: original.id, cwd: "/one")
      let renamed = ACPWorkspaceFolder(cwd: "/two", name: "Renamed", icon: "star", tint: "green")
      await store.updateWorkspace(
        original.id,
        snapshot: .init(folders: [
          .init(cwd: "/three", name: "Three"), .init(cwd: "/one", name: "One"), renamed,
        ]))
      store.reconnect(original.id)
      await store.flushPersistence()
      let restored = RemoteAgentStore(file: file)
      let host = try XCTUnwrap(restored.host(original.id))
      XCTAssertEqual(restored.folders(for: host).map(\.cwd), ["/two", "/one", "/three"])
      XCTAssertEqual(restored.folders(for: host).first, renamed)
      await store.updateWorkspace(
        original.id, snapshot: .init(folders: [.init(cwd: "/one", name: "One")]))
      XCTAssertEqual(
        store.folders(for: try XCTUnwrap(store.host(original.id))).map(\.cwd), ["/one"])
      await store.updateWorkspace(
        original.id, snapshot: .init(folders: [.init(cwd: "/one", name: "One"), renamed]))
      XCTAssertEqual(
        store.folders(for: try XCTUnwrap(store.host(original.id))).map(\.cwd), ["/two", "/one"])
    }
  }

  func testRemoteTranscriptUsesSharedMessageRendering() throws {
    let conversation = RemoteAgentConversation(
      cwd: "/work",
      messages: [
        .init(role: "user", text: "Question"), .init(role: "thought", text: "Reasoning"),
        .init(role: "tool", text: "Result", status: "completed"),
        .init(role: "plan", text: "Next step"),
        .init(role: "assistant", text: "Answer"),
      ])
    let presentation = conversation.presentation
    XCTAssertEqual(presentation.id, conversation.id)
    XCTAssertEqual(presentation.messages.map(\.id), conversation.messages.map(\.id))
    XCTAssertEqual(presentation.messages.first?.role, .user)
    XCTAssertEqual(presentation.messages.last?.text, "Answer")
    let reasoning = MessageContentFilter.render(presentation.messages[1].text)
    XCTAssertEqual(reasoning.hiddenSections.first?.tag, "think")
    XCTAssertTrue(reasoning.visibleText.isEmpty)
    let tool = try XCTUnwrap(
      MessageContentFilter.render(presentation.messages[2].text).hiddenSections.first)
    XCTAssertEqual(ToolCallParser.parse(tool.content).first?.body, "completed\nResult")
    let plan = try XCTUnwrap(
      MessageContentFilter.render(presentation.messages[3].text).hiddenSections.first)
    XCTAssertEqual(ToolCallParser.parse(plan.content).first?.body, "Next step")
    XCTAssertEqual(conversation.summary, ConversationSummary(conversation: presentation))
  }

  func testRemoteSummaryPreservesRecentMessagesHiddenContentAndUnsentDrafts() {
    var chat = RemoteAgentConversation(cwd: "/work", createdAt: nil,
      messages: (1...8).map { .init(role: "assistant", text: "Answer \($0)") })
    for message in [RemoteAgentMessage(role: "thought", text: "Private reasoning"),
      .init(role: "tool", text: "Result", toolName: "read",
        toolInput: .object(["path": .string("README.md")])),
      .init(role: "assistant", text: "")]
    {
      chat.messages.append(message)
      XCTAssertEqual(chat.summary, ConversationSummary(conversation: chat.presentation))
    }
    XCTAssertEqual(chat.summary.preview, "Answer 8")
    chat.unsentMessages = [.init(message: .init(role: "user", text: "diff"), command: "review")]
    XCTAssertEqual(chat.summary, ConversationSummary(conversation: chat.presentation))
    XCTAssertEqual(chat.summary.preview, "/review diff")
    XCTAssertEqual(chat.summary.previewMessages.count, 6)
  }
  func testOpenCodeToolDetailsSurviveCachingAndUseTheLocalToolRows() throws {
    let conversation = RemoteAgentConversation(cwd: "/work", messages: [
      .init(role: "tool", text: "read\nFile contents", status: "completed",
        toolName: "read", toolInput: .object(["path": .string("README.md")])),
      .init(role: "tool", text: "bash\nCommand failed", status: "error",
        toolName: "bash", toolInput: .object(["command": .string("make")])),
      .init(role: "tool", text: "bash", status: "streaming",
        toolName: "bash", toolInput: .string("{\n\"command\":")),
    ])
    let cached = try JSONDecoder().decode(
      RemoteAgentConversation.self, from: JSONEncoder().encode(conversation))
    let entries = try cached.presentation.messages.map { message in
      let section = try XCTUnwrap(MessageContentFilter.render(message.text).hiddenSections.first)
      return try XCTUnwrap(ToolCallParser.parse(section.content).first)
    }
    XCTAssertEqual(entries.map(\.name), ["read", "bash", "bash"])
    XCTAssertEqual(entries[0].params, #"{"path":"README.md"}"#)
    XCTAssertEqual(entries[0].body, "completed\nFile contents")
    XCTAssertTrue(entries[1].hasError)
    XCTAssertTrue(entries[1].body.contains("Command failed"))
    XCTAssertEqual(
      try JSONDecoder().decode(JSONValue.self, from: Data(entries[2].params.utf8)),
      conversation.messages[2].toolInput)
  }

  private func withStore(
    _ bookmarks: [RemoteAgentBookmark],
    body: (RemoteAgentStore, URL) throws -> Void
  ) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "remote-host-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("connections.json")
    try JSONEncoder().encode(bookmarks).write(to: file)
    try body(RemoteAgentStore(file: file), file)
  }

  private func withStore(
    _ bookmarks: [RemoteAgentBookmark],
    removeCredentials: Bool = false,
    body: (RemoteAgentStore, URL) async throws -> Void
  ) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-host-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("connections.json")
    try JSONEncoder().encode(bookmarks).write(to: file)
    let store = RemoteAgentStore(file: file)
    var failure: (any Error)?
    do { try await body(store, file) } catch { failure = error }
    if removeCredentials {
      for host in store.connections { _ = await store.remove(host.id) }
    }
    await store.flushPersistence()
    if let failure { throw failure }
  }

  func testLegacyWorkspaceConnectionsBecomeOneHostWithoutLosingChats() async throws {
    let url = try XCTUnwrap(URL(string: "wss://worker.example/acp"))
    var first = RemoteAgentBookmark(
      name: "Worker", url: url, cwd: "/work/one",
      sessionID: "one", messages: [.init(role: "user", text: "First conversation")],
      pinnedFolderPaths: ["/work/one"])
    var second = RemoteAgentBookmark(
      name: "Worker", url: url, cwd: "/work/two",
      sessionID: "two", messages: [.init(role: "user", text: "Second conversation")],
      pinnedFolderPaths: ["/work/two", "/work/one"])
    first.pinnedConversationIDs = [first.id]
    second.pinnedConversationIDs = [second.id, first.id]
    try await withStore([first, second]) { store, file in
      XCTAssertEqual(store.connections.count, 1)
      let host = try XCTUnwrap(store.connections.first)
      XCTAssertEqual(host.id, first.id)
      XCTAssertEqual(host.pinnedFolderPaths, ["/work/one", "/work/two"])
      XCTAssertEqual(host.pinnedConversationIDs, [first.id, second.id])
      XCTAssertEqual(Set(store.folders(for: host).map(\.cwd)), Set(["/work/one", "/work/two"]))
      XCTAssertEqual(
        Set(store.conversations(for: host).compactMap(\.sessionID)), Set(["one", "two"]))
      let newChat = RemoteAgentConversation(cwd: "/work/one", title: "New conversation")
      store.update(host.id, conversation: newChat)
      await store.flushPersistence()
      let reloaded = RemoteAgentStore(file: file)
      let reloadedHost = try XCTUnwrap(reloaded.connections.first)
      XCTAssertEqual(reloadedHost.pinnedConversationIDs, [first.id, second.id])
      XCTAssertEqual(reloaded.conversations(for: reloadedHost).count, 3)
      XCTAssertTrue(reloaded.conversations(for: reloadedHost).contains { $0.id == newChat.id })
    }
  }

  func testDiscoveryKeepsOpaqueSessionIdentityAndIsolatesHosts() async throws {
    let first = RemoteAgentBookmark(
      name: "First", url: try XCTUnwrap(URL(string: "wss://first.example/acp")), cwd: "/work")
    let second = RemoteAgentBookmark(
      name: "Second", url: try XCTUnwrap(URL(string: "wss://second.example/acp")), cwd: "/work")
    try await withStore([first, second]) { store, file in
      let snapshot = ACPWorkspaceSnapshot(
        folders: [.init(cwd: "/work", name: "Project")],
        sessions: [.init(sessionID: "opaque-session", cwd: "/work", title: "Remote chat")])
      await store.updateWorkspace(first.id, snapshot: snapshot)
      let firstHost = try XCTUnwrap(store.host(first.id))
      let chat = try XCTUnwrap(store.conversations(for: firstHost).first)
      await store.updateWorkspace(first.id, snapshot: snapshot)
      XCTAssertEqual(
        store.conversations(for: try XCTUnwrap(store.host(first.id))).first?.id, chat.id)
      XCTAssertTrue(store.conversations(for: try XCTUnwrap(store.host(second.id))).isEmpty)
      var updated = chat
      updated.messages = [.init(role: "user", text: "Continue")]
      store.update(first.id, conversation: updated)
      await store.flushPersistence()
      let reloaded = RemoteAgentStore(file: file)
      XCTAssertEqual(
        reloaded.conversations(for: try XCTUnwrap(reloaded.host(first.id))).first?.messages.first?
          .text, "Continue")
      XCTAssertTrue(reloaded.conversations(for: try XCTUnwrap(reloaded.host(second.id))).isEmpty)
      store.deleteConversation(chat.id, hostID: first.id)
      await store.updateWorkspace(first.id, snapshot: .init())
      await store.flushPersistence()
      let deleted = RemoteAgentStore(file: file)
      XCTAssertTrue(deleted.conversations(for: try XCTUnwrap(deleted.host(first.id))).isEmpty)
    }
  }

  func testHostColorApprovalStateAndReconnectRevisionPersist() async throws {
    let original = RemoteAgentBookmark(
      name: "Workstation",
      url: try XCTUnwrap(URL(string: "ws://192.168.1.5:19283/acp")), cwd: "/work",
      accentColor: "custom:#22AA55", requiresApproval: true)
    try await withStore([original]) { store, file in
      store.reconnect(original.id)
      await store.flushPersistence()
      let updated = try XCTUnwrap(store.host(original.id))
      XCTAssertNotNil(updated.revision)
      let reloaded = try XCTUnwrap(RemoteAgentStore(file: file).host(original.id))
      XCTAssertEqual(reloaded.accentColor, "custom:#22AA55")
      XCTAssertEqual(reloaded.requiresApproval, true)
      XCTAssertEqual(reloaded.revision, updated.revision)
      XCTAssertEqual(reloaded.url, original.url)
    }
  }

  func testRenamePersistsWithoutChangingConnectionOrCachedChats() async throws {
    let original = RemoteAgentBookmark(
      name: "Worker", url: try XCTUnwrap(URL(string: "wss://worker.example/acp")), cwd: "/work",
      conversations: [.init(cwd: "/work", sessionID: "opaque-session", title: "Saved chat")],
      accentColor: "green", requiresApproval: true)
    try await withStore([original]) { store, file in
      try await store.rename(original.id, to: "  Home server\n")
      let renamed = try XCTUnwrap(RemoteAgentStore(file: file).host(original.id))
      XCTAssertEqual(renamed.name, "Home server")
      XCTAssertEqual(renamed.url, original.url)
      XCTAssertEqual(renamed.cwd, original.cwd)
      XCTAssertEqual(renamed.revision, original.revision)
      XCTAssertEqual(renamed.accentColor, original.accentColor)
      XCTAssertEqual(renamed.requiresApproval, original.requiresApproval)
      XCTAssertEqual(renamed.conversations?.first?.sessionID, "opaque-session")
      for invalid in [" \n ", String(repeating: "a", count: 201)] {
        do {
          try await store.rename(original.id, to: invalid)
          XCTFail("Invalid host names must be rejected")
        } catch is JSONRPCError {}
      }
      XCTAssertEqual(store.host(original.id)?.name, "Home server")
    }
  }

  func testDisconnectReturnsToLocalAndPreservesRemoteHistory() throws {
    let original = RemoteAgentBookmark(
      name: "Worker", url: try XCTUnwrap(URL(string: "wss://worker.example/acp")), cwd: "/work",
      conversations: [.init(cwd: "/work", messages: [.init(role: "user", text: "Saved")])])
    try withStore([original]) { store, _ in
      let hosts = HostNavigationStore(remotes: store)
      hosts.selectHost(original.id, isOffline: true)
      let conversation = try XCTUnwrap(store.host(original.id)?.conversations?.first)
      let chat = RemoteAgentChat(bookmark: original, conversation: conversation, store: store)
      hosts.activeChat = chat
      chat.connected = true
      XCTAssertTrue(hosts.isConnected(original.id))
      hosts.selectedConversationID = conversation.id
      hosts.selectHost(original.id, isOffline: false)
      XCTAssertFalse(hosts.loading)
      XCTAssertTrue(hosts.activeChat === chat)
      XCTAssertEqual(hosts.selectedConversationID, conversation.id)
      XCTAssertEqual(hosts.connectionState(original.id, isOffline: false), .connected)
      XCTAssertEqual(hosts.connectionState(original.id, isOffline: true), .disconnected)
      hosts.disconnect(original.id)
      XCTAssertFalse(hosts.isConnected(original.id))
      XCTAssertEqual(hosts.connectionState(original.id, isOffline: false), .disconnected)
      XCTAssertFalse(chat.connected)
      XCTAssertNil(hosts.selectedHostID)
      XCTAssertNil(hosts.activeChat)
      XCTAssertEqual(store.host(original.id)?.conversations?.first?.messages.first?.text, "Saved")
    }
  }

  func testOfflineHostSelectionAndReconnectDoNotStartDiscovery() throws {
    let original = RemoteAgentBookmark(
      name: "Worker", url: try XCTUnwrap(URL(string: "wss://worker.example/acp")), cwd: "/work")
    try withStore([original]) { store, _ in
      let hosts = HostNavigationStore(remotes: store)
      hosts.selectHost(original.id, isOffline: true)
      XCTAssertFalse(hosts.loading)
      XCTAssertFalse(hosts.isConnected(original.id))
      XCTAssertEqual(hosts.connectionState(original.id, isOffline: true), .disconnected)
      XCTAssertTrue(hosts.error?.contains("Airplane Mode") == true)
      hosts.reconnect(original.id, isOffline: true)
      XCTAssertNil(store.host(original.id)?.revision)
      XCTAssertFalse(hosts.loading)
    }
  }

  func testInvalidCredentialsNeedUserActionAndSelectingTheHostRetriesWithoutLosingState() async throws {
    let original = RemoteAgentBookmark(
      name: "Worker", url: try XCTUnwrap(URL(string: "wss://worker.example/acp")), cwd: "/work")
    try await withRemoteManagementStore(original) { store in
      let hosts = HostNavigationStore(remotes: store)
      XCTAssertEqual(hosts.connectionState(original.id, isOffline: false), .disconnected)
      // No credential was stored for this bookmark, so discovery fails before networking.
      hosts.selectHost(original.id, isOffline: false)
      XCTAssertEqual(hosts.connectionState(original.id, isOffline: false), .connecting)
      XCTAssertEqual(hosts.connectionState(original.id, isOffline: true), .disconnected)
      for _ in 0..<500 {
        if !hosts.loading { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertFalse(hosts.loading)
      XCTAssertNotNil(hosts.error)
      XCTAssertEqual(hosts.connectionState(original.id, isOffline: false), .failed)
      XCTAssertEqual(hosts.connectionState(original.id, isOffline: true), .disconnected)
      hosts.selectHost(original.id, isOffline: false)
      XCTAssertTrue(hosts.loading)
      for _ in 0..<500 {
        if !hosts.loading { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertFalse(hosts.loading)
      XCTAssertNotNil(hosts.error)
      hosts.selectHost(nil, isOffline: false)
      XCTAssertEqual(hosts.connectionState(original.id, isOffline: false), .failed)
      hosts.reconnect(original.id, isOffline: false)
      XCTAssertEqual(hosts.connectionState(original.id, isOffline: false), .connecting)
      hosts.disconnect(original.id)
      await Task.yield()
      XCTAssertEqual(hosts.connectionState(original.id, isOffline: false), .disconnected)
    }
  }

  func testFailedChatConnectionSurvivesSuspensionAndClearsOnDisconnect() async throws {
    let original = RemoteAgentBookmark(
      name: "Worker", url: try XCTUnwrap(URL(string: "wss://worker.example/acp")), cwd: "/work")
    try await withRemoteManagementStore(original) { store in
      let hosts = HostNavigationStore(remotes: store)
      let chat = RemoteAgentChat(
        bookmark: original, conversation: .init(cwd: "/work"), store: store)
      hosts.activeChat = chat
      chat.connect()
      XCTAssertEqual(hosts.connectionState(original.id, isOffline: false), .connecting)
      for _ in 0..<500 {
        if !chat.busy { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertFalse(chat.busy)
      XCTAssertNotNil(chat.error)
      XCTAssertEqual(hosts.connectionState(original.id, isOffline: false), .failed)
      hosts.suspendConnections()
      XCTAssertEqual(hosts.connectionState(original.id, isOffline: false), .failed)
      hosts.disconnect(original.id)
      XCTAssertEqual(hosts.connectionState(original.id, isOffline: false), .disconnected)
    }
  }

  func testRemoteChatUsesLiveOfflinePolicyForConnectSendAndManagement() async throws {
    var workspace = ACPWorkspaceSnapshot()
    workspace.canManageSessions = true
    let original = RemoteAgentBookmark(
      name: "Worker", url: try XCTUnwrap(URL(string: "wss://worker.example/acp")), cwd: "/work",
      workspace: workspace)
    var offline = false
    let chat = RemoteAgentChat(
      bookmark: original, conversation: .init(cwd: "/work", sessionID: "remote-session"),
      isOffline: { offline })
    offline = true
    chat.connect()
    XCTAssertFalse(chat.busy)
    XCTAssertFalse(chat.connected)
    XCTAssertTrue(chat.error?.contains("Airplane Mode") == true)
    chat.connected = true
    chat.send("Must not send")
    XCTAssertTrue(chat.messages.isEmpty)
    // The host capability comes from the repository, so test remote management there as well.
    try await withRemoteManagementStore(original) { store in
      let managed = RemoteAgentChat(
        bookmark: original, conversation: .init(cwd: "/work", sessionID: "remote-session"),
        store: store, isOffline: { offline })
      do {
        try await managed.manage(title: "Renamed")
        XCTFail("Offline management should fail before opening a connection")
      } catch is MaiCore.InternetAccessError {
      }
      XCTAssertFalse(managed.busy)
    }
  }

  private func withRemoteManagementStore(
    _ bookmark: RemoteAgentBookmark, body: (RemoteAgentStore) async throws -> Void
  ) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent("connections.json")
    try JSONEncoder().encode([bookmark]).write(to: file)
    try await body(RemoteAgentStore(file: file))
  }
}


@Test("Background remote cache saves preserve the newest chat and subsequent deletion")
@MainActor
func backgroundRemoteCachePersistence() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("connections.json")
    let url = try #require(URL(string: "https://worker.example"))
    let host = RemoteAgentBookmark(name: "Worker", url: url, cwd: "/work")
    try JSONEncoder().encode([host]).write(to: file)
    let store = RemoteAgentStore(file: file)
    var chat = RemoteAgentConversation(cwd: "/work")
    chat.title = "Earlier response"
    store.update(host.id, conversation: chat)
    chat.title = "Latest response"
    store.update(host.id, conversation: chat)
    await store.flushPersistence()
    #expect(RemoteAgentStore(file: file).host(host.id)?.conversations?.first?.title == "Latest response")

    chat.title = "Pending update"
    store.update(host.id, conversation: chat)
    store.deleteConversation(chat.id, hostID: host.id)
    await store.flushPersistence()
    #expect(RemoteAgentStore(file: file).host(host.id)?.conversations?.isEmpty == true)
}
