import Testing
@testable import MaiCore

@Test("Source recall follows references to definitions and preserves Unicode offsets")
func indexedSourceRecall() async throws {
  let store = IndexedSources()
  let text = "🦊 rule: Q18 and H92\nold note\nQ18 standard capacity 29\nH92 holiday reduction 6"
  let id = try #require(await store.retain(owner: "a", label: "guide", text: text))
  let hits = try await store.recall(owner: "a", id: id, queries: ["Q18", "H92"], offset: 0, limit: 900)
  #expect(hits.text.contains("L3 @29: Q18 standard capacity 29"))
  #expect(hits.text.contains("L4 @54: H92 holiday reduction 6"))
  let ranked = try await store.recall(owner: "a", id: id, queries: ["reduction holiday"], offset: 0, limit: 900)
  #expect(ranked.text.contains("H92 holiday reduction"))
  let page = try await store.recall(owner: "a", id: id, queries: [], offset: 54, limit: 128)
  #expect(page.text.contains("H92 holiday reduction 6"))
}

@Test("A source cannot be read from another session or after eviction")
func indexedSourceIsolation() async throws {
  let store = IndexedSources(capacity: 8)
  let id = try #require(await store.retain(owner: "a", label: "one", text: "private"))
  let other = try await store.recall(owner: "b", id: id, queries: [], offset: 0, limit: 128)
  #expect(other.isError)
  _ = await store.retain(owner: "a", label: "two", text: "next")
  let expired = try await store.recall(owner: "a", id: id, queries: [], offset: 0, limit: 128)
  #expect(expired.isError)
}

@Test("A batch of large tool results remains searchable after the prompt is shortened")
func indexedBatchRecall() async throws {
  let body = String(repeating: "padding\n", count: 300)
  let original = ["one", "two"].map { id in
    AgentMessage(role: .tool, content: [.toolResult(ToolResult(
      callID: id, text: body + "answer-\(id)\n" + body))])
  }
  var projected = original
  AgentRollingContext.projectSources(&projected, activeTaskID: nil, batchBytes: 1200)
  let scope = IndexedSourceScope(store: IndexedSources(), owner: "chat", byteBudget: 1200)
  for message in projected {
    let preview = try #require(message.toolResults.first)
    #expect(preview.text.contains(message.id))
    #expect(preview.text.utf8.count <= 600)
    let args: [String: JSONValue] = ["id": .string(message.id), "queries": .array([.string("answer")])]
    let result = try await scope.recall(args, in: original)
    #expect(result.text.contains("answer-" + preview.callID))
    let removed = try await scope.recall(args, in: [])
    #expect(removed.isError)
  }
}

@Test("One search follows an identifier across retained files and excludes removed sources")
func indexedCrossFileRecall() async throws {
  let scope = IndexedSourceScope(store: IndexedSources(), owner: "chat", byteBudget: 3000)
  var messages: [AgentMessage] = []
  for (name, body) in [("route", "active = Q18"), ("policy", "Q18 = 29"), ("old", "Q18 = 14")] {
    let id = try #require(await scope.retain(label: name, text: body))
    let result = ToolResult(callID: name, content: [.text("preview")],
      structuredContent: .object(["indexed_source": .string(id)]))
    messages.append(AgentMessage(role: .tool, content: [.toolResult(result)]))
  }
  let output = try await scope.recall(["queries": .array([.string("Q18")])], in: Array(messages.prefix(2)))
  #expect(output.text.contains("active = Q18"))
  #expect(output.text.contains("Q18 = 29"))
  #expect(!output.text.contains("Q18 = 14"))
}
