import MaiACP
import MaiCore
import XCTest

@testable import PocketMai

final class WorkspaceReviewTests: XCTestCase {
  func testCompletedReviewUsesCanonicalIssueAndPullRequestLinks() throws {
    let messages: [ChatMessage] = [
      .init(role: .user, text: "Review https://github.com/Owner/Project/issues/8#issuecomment-1"),
      .init(role: .assistant, text: "The reproduction only covers a cold start."),
      .init(role: .user, text: "Review PR #9"),
      .init(role: .tool, text: AgentTooling.makeRunBlock(
        toolName: "github_pr", argumentsJSON: #"{"repo":"git@github.com:owner/project.git","number":9}"#,
        result: "Pull request details")),
      .init(role: .assistant, text: "<think>private notes</think>\nCheck the error path before merging."),
    ]
    let drafts = WorkspaceReviewDraft.collect(from: messages, isResponding: false)
    XCTAssertEqual(drafts.count, 2)
    let issue = try XCTUnwrap(drafts.first { $0.target.kind == .issue })
    XCTAssertEqual(issue.target.url.absoluteString, "https://github.com/owner/project/issues/8")
    XCTAssertEqual(issue.text, "The reproduction only covers a cold start.")
    let pull = try XCTUnwrap(drafts.first { $0.target.kind == .pullRequest })
    XCTAssertEqual(pull.target.url.absoluteString, "https://github.com/owner/project/pull/9")
    XCTAssertEqual(pull.text, "Check the error path before merging.")
    XCTAssertEqual(WorkspaceReviewDraft.collect(from: messages, isResponding: true).map(\.id), [issue.id])
  }

  func testPostedReviewRetainsReviewTextInsteadOfTheConfirmation() throws {
    let messages: [ChatMessage] = [
      .init(role: .user, text: "Review and post on https://github.com/owner/project/pull/9"),
      .init(role: .assistant, text: AgentTooling.makeRunBlock(
        toolName: "github_review", argumentsJSON: #"{"repo":"owner/project","number":9,"body":"Check the error path."}"#,
        result: "Created (id: 42): https://github.com/owner/project/pull/9#pullrequestreview-42")),
      .init(role: .assistant, text: "Posted the review."),
    ]
    let review = try XCTUnwrap(WorkspaceReviewDraft.collect(from: messages, isResponding: false).first)
    XCTAssertEqual(review.target.number, 9)
    XCTAssertEqual(review.text, "Check the error path.")
    XCTAssertTrue(review.isPosted)
  }
}
