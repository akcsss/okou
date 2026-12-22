#if STAGING
  import ChatData
  import ChatDomain
  import Foundation
  import SwiftUI

  /// Only the explicit measurement run uses a local, isolated workspace data source.
  /// The app and Clerk restore the TEST identity in the normal way.
  enum StartupFixture {
    static let target = "12345678-0000-4000-8000-000000000000"
    static let sizes = [20, 1000, 5000]
    static let size = Int(ProcessInfo.processInfo.environment["BENCH_SIZE"] ?? "") ?? 0
    static let probes = size > 0 && ProcessInfo.processInfo.environment["BENCH_PROBE"] != "off"
    static let base = URL(string: "https://launch-sample.invalid")
    static let lastEvent = "61000000-0000-4000-8000-000000000002"
    static func thread(_ index: Int) -> String {
      String(format: "12345678-0000-4000-8000-%012d", index)
    }
    static func project(_ index: Int) -> String {
      String(format: "34567890-0000-4000-8000-%012d", index)
    }

    static func workspace(
      count: Int, scopeID: String, userID: String, workspaceID: String
    ) -> NotificationWorkspace? {
      guard let base, sizes.contains(count) else { return nil }
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [StartupTransport.self]
      let client = APIClient(
        baseURL: base, clientVersion: "1", session: URLSession(configuration: configuration),
        member: WorkspaceMemberID(userID: userID, workspaceID: workspaceID),
        bearerToken: { "local-test-session" })
      let cache = ChatCache(
        scope: ChatCacheScope(apiBaseURL: base, userID: "sample", workspaceID: "local-\(count)"))
      return NotificationWorkspace(
        scopeID: scopeID, userID: userID, workspaceID: workspaceID, client: client,
        sync: ChatSync(client: client, cache: cache), cache: cache)
    }

    static func prepare(_ count: Int) async throws {
      guard
        let data = workspace(
          count: count, scopeID: "local", userID: "sample", workspaceID: "local-\(count)"),
        let cache = data.cache
      else { throw URLError(.badURL) }
      let cursor = ChatCacheCursor(eventID: "snapshot-8000", seqID: 8000)
      _ = try await cache.replaceThreadList(snapshot: snapshot(count), cursor: cursor, events: [])
      let history = [event(1), event(2)]
      try await cache.replaceHistory(
        threadID: target, rows: history,
        cursor: ChatCacheCursor(eventID: lastEvent, seqID: 2), schemaVersion: 9)
      let sync = data.sync
      _ = try await sync.indicators()
      let projects = try await sync.projectList()
      let restored = await sync.cachedThreadList()
      let messages = await sync.cachedHistory(threadID: target)
      guard projects.count == 3, restored?.threads.count == count,
        restored?.threads.first?.id == target,
        messages?.messages.first?.text == "Morning practice at 8",
        try await cache.loadIndicators() != nil
      else { throw URLError(.cannotDecodeContentData) }
      await cache.close()
    }

    static func event(_ index: Int) -> ChatCacheEvent {
      let id = String(format: "61000000-0000-4000-8000-%012d", index)
      let kind = index == 1 ? "output.message" : "run.completed"
      let payload = index == 1 ? #"{"content":"Morning practice at 8"}"# : "null"
      let raw = """
        {"id":"\(id)","chatThreadId":"\(target)","runId":"61000001-0000-4000-8000-000000000001",\
        "revokesEventId":null,"contextType":null,"contextId":null,"runEventSequenceNumber":null,\
        "runEventId":null,"seqId":\(index),"createdAt":"2026-12-20T10:20:00.000Z",\
        "eventType":"\(kind)","payload":\(payload)}
        """
      return ChatCacheEvent(id: id, seqID: index, data: Data(raw.utf8))
    }

    private static func snapshot(_ count: Int) throws -> Data {
      var rows = [[String: Any]]()
      for index in 0..<count {
        let suffix = String(format: "%02d.%03d", index % 60, index % 777)
        let stamp = "2026-12-20T12:30:\(suffix)Z"
        let title = index % 9 == 0 ? "📋 Weekly notes \(index)" : "Practice plan \(index)"
        var row: [String: Any] = [
          "id": thread(index), "title": index == 0 ? "Tennis schedule" : title,
          "createdAt": stamp, "updatedAt": stamp, "sortAt": stamp,
          "archived": index % 13 == 8, "hidden": false, "muted": index % 23 == 3,
          "modelSettings": [String: Any](), "cloudBrowserEnabled": false
        ]
        if index % 3 == 2 { row["projectId"] = project((index / 3) % 3) }
        if index == 0 {
          row["pinnedAt"] = stamp
          row["pinOrder"] = "a000001"
        }
        rows.append(row)
      }
      let body: [String: Any] = [
        "cacheFormat": "projectEvents", "chatThreads": rows, "latestEventId": "snapshot-8000",
        "latestSeqId": 8000
      ]
      return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }
  }

  struct StartupPreparation: View {
    @State private var status = "Preparing samples"
    var body: some View {
      Text(verbatim: status).accessibilityIdentifier("prepared-samples")
        .task {
          do {
            if ProcessInfo.processInfo.arguments.contains("--read-startup") {
              let directory = FileManager.default.temporaryDirectory
              let files = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)
              let samples = try files.filter { $0.lastPathComponent.hasPrefix("timing-") }
                .map { try String(contentsOf: $0, encoding: .utf8) }
              status = samples.joined(separator: ";")
              return
            }
            for count in StartupFixture.sizes {
              try await StartupFixture.prepare(count)
            }
            status = "Ready 20 1000 5000"
          } catch {
            status = "Preparation failed \(error.localizedDescription)"
          }
        }
    }
  }
#endif
