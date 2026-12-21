#if DEBUG || STAGING
  import CCState
  import CCStateSwiftUI
  import ChatData
  import ChatDomain
  import SwiftUI

  /// Isolated local preview of all native chat message cards, their detail sheets, and a ZIP
  /// artifact preview.
  struct ChatCardsGallery: View {
    @State private var preview = Result { try ChatCardsPreview() }

    var body: some View {
      Group {
        switch preview {
        case .success(let preview):
          StoreProvider(preview.graph) {
            ScrollView {
              VStack(alignment: .leading, spacing: OkouSpace.lg) {
                Text(verbatim: "Local preview · Isolated fixture")
                  .font(.okou(.caption)).foregroundStyle(OkouColor.mutedForeground)
                MessageBodyView(
                  text: preview.cardsMessage, baseURL: preview.origin, markdown: preview.markdown,
                  actionContext: MessageActionContext(threadID: preview.thread.id),
                  connectorActions: preview.connectors, permissionActions: preview.permissions,
                  approvals: preview.approvals, artifacts: preview.artifacts, loadsActions: true
                )
                ForEach(Array(preview.tailMessages.enumerated()), id: \.offset) { index, copy in
                  Text(verbatim: copy)
                    .font(.okou(.body))
                    .foregroundStyle(OkouColor.mutedForeground)
                    .accessibilityIdentifier("chat-cards-tail-\(index)")
                }
              }
              .frame(maxWidth: OkouControl.readableWidth, alignment: .leading)
              .padding(OkouControl.pageInset)
              .frame(maxWidth: .infinity)
            }
            .messageArtifactPreview(viewer: preview.artifacts, markdown: preview.markdown)
            .connectorAuthorization(
              store: preview.connectors, failureTitle: "Unable to open connector")
          }
        case .failure(let error):
          Text(verbatim: error.localizedDescription).padding(OkouControl.pageInset)
        }
      }
      .background(OkouColor.background)
      .navigationTitle(Text(verbatim: "Message cards & sheets"))
      .navigationBarTitleDisplayMode(.inline)
      .modifier(OkouAppearance())
      .onDisappear { if case .success(let preview) = preview { preview.close() } }
    }
  }

  @MainActor private final class ChatCardsPreview {
    let origin: URL
    let thread: ChatThread
    let graph: CCState.Store
    let approvals: ApprovalCardRegistry
    let connectors: ConnectorActionStore
    let permissions: PermissionActionRegistry
    let artifacts: MessageArtifactStore
    let markdown: MessageMarkdownCache
    let tailMessages: [String]
    let cardsMessage: String
    private let remoteDevices: RemoteDeviceResources
    private let remoteLifetime = CCState.State(true)
    private let lifecycleTasks = LifecycleTasks()
    private let session: URLSession
    private let host: String

    init() throws {
      host = UUID().uuidString.lowercased() + ".chat-cards.invalid"
      guard let origin = URL(string: "https://" + host) else { throw APIClientError.invalidURL }
      self.origin = origin
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [ChatCardsPreviewTransport.self]
      session = URLSession(configuration: configuration)
      let member = WorkspaceMemberID(userID: "user_preview", workspaceID: "org_preview")
      let client = APIClient(
        baseURL: origin, clientVersion: "1.0.0", session: session, member: member
      ) {
        "local-preview"
      }
      let sync = ChatSync(client: client)
      let commands = ChatCommands(client: client, sync: sync)
      thread = ChatThread(
        id: ChatCardsPreviewTransport.threadID,
        title: "Chat cards preview",
        createdAt: .now, updatedAt: .now, sortAt: .now, pinnedAt: nil, pinOrder: nil)
      let graph = CCState.Store()
      self.graph = graph
      let featureSwitches = SidebarFeatureSwitches(enabled: ["mailBatchSend"])
      let confirmedSwitches = CCState.State(
        WorkspaceFeatureSwitches.Confirmed(switches: featureSwitches, revision: 1))
      let switchesComputed = Computed { try $0(confirmedSwitches) }
      remoteDevices = RemoteDeviceResources(
        client: client, graph: graph, lifetime: remoteLifetime,
        lifecycleTasks: lifecycleTasks, sleep: { _ in })
      approvals = ApprovalCardRegistry(
        thread: thread, commands: commands, sync: sync, graph: graph,
        featureSwitches: switchesComputed, remoteDevices: remoteDevices, didFail: { _ in },
        didContinue: {})
      connectors = ConnectorActionStore(
        service: commands.connectorActions, graph: graph, commands: commands, thread: thread,
        didContinue: {}, didFail: { _ in })
      permissions = PermissionActionRegistry(
        commands: commands, sync: sync, graph: graph, didFail: { _ in }, didContinue: {})
      markdown = MessageMarkdownCache(baseURL: origin)
      artifacts = MessageArtifactStore(
        service: commands.artifacts, webURL: origin, markdown: markdown, graph: graph,
        didFail: { _ in })
      tailMessages = (1...3).map { index in
        "Follow-up note \(index): Transcript content below the cards should stay anchored after closing a sheet."
      }
      cardsMessage = Self.previewLinks(base: origin.absoluteString).joined(separator: "\n\n")
      permissions.activate(owner: UUID())
      approvals.activate()
    }

    private static func previewLinks(base: String) -> [String] {
      let threadID = ChatCardsPreviewTransport.threadID
      func form(_ id: String, _ message: String, _ properties: String, required: String = "[]")
        -> String
      {
        let payload = """
          {"v":1,"source":"Calendar preview","message":"\(message)","requestedSchema":{
            "type":"object","properties":\(properties),"required":\(required)}}
          """
        let encoded = Data(payload.utf8).base64EncodedString()
          .replacingOccurrences(of: "+", with: "-")
          .replacingOccurrences(of: "/", with: "_")
          .replacingOccurrences(of: "=", with: "")
        return "\(base)/elicitation/\(id)?payload=\(encoded)&threadId=\(threadID)"
      }
      let token = "vm0_browser_user_action_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
      let batchItems =
        "%5B%7B%22connectorSlug%22%3A%22github%22%2C%22permission%22%3A%22pull_request%3Awrite%22%7D%2C%7B%22connectorSlug%22%3A%22slack%22%2C%22permission%22%3A%22message%3Awrite%22%7D%5D"
      return [
        form("75000000-0000-4000-8000-000000000071", "Check your availability for Monday?", "{}"),
        form(
          "75000000-0000-4000-8000-000000000072", "How should we share your availability?",
          """
          {"detail":{"type":"string","title":"Calendar details","enum":["busy","all","none"],
            "enumNames":["Free or busy only","Include event titles","Don’t share"]}}
          """, required: #"["detail"]"#),
        form(
          "75000000-0000-4000-8000-000000000073", "Choose a day for the workshop.",
          """
          {"day":{"type":"string","title":"Day","enum":["Monday","Tuesday","Wednesday",
            "Thursday","Friday","Saturday"]}}
          """, required: #"["day"]"#),
        form(
          "75000000-0000-4000-8000-000000000074", "Complete the event details.",
          """
          {"name":{"type":"string","title":"Event name","minLength":2},
           "seats":{"type":"integer","title":"Seats","minimum":1,"default":4},
           "remind":{"type":"boolean","title":"Send a reminder"},
           "rooms":{"type":"array","title":"Rooms","items":{"type":"string","enum":["East","West"]}}}
          """, required: #"["name","seats"]"#),
        "\(base)/mail/drafts/75000000-0000-4000-8000-000000000041",
        "\(base)/mail/drafts/batch?batch=75000000-0000-4000-8000-000000000043",
        "\(base)/connectors/permissions?orgId=org_preview&userId=user_preview&connectorSlug=github&permission=pull_request%3Awrite&action=allow&expiresIn=24h&method=POST&path=%2Frepos%2Fokou-ai%2Fokou%2Fpulls&reason=Create+PR+for+iOS+chat+card+updates&threadId=\(threadID)&callbackPrompt=Continue+after+allowing+GitHub",
        "\(base)/connectors/permissions/batch?orgId=org_preview&userId=user_preview&action=allow&expiresIn=24h&items=\(batchItems)&threadId=\(threadID)&callbackPrompt=Continue+after+allowing+batch",
        "\(base)/chats/\(threadID)?remoteConnectionApproval=75000000-0000-4000-8000-000000000051&actionId=75000000-0000-4000-8000-000000000052&reason=Run+iOS+build+verification+and+inspect+simulator+logs+on+your+MacBook+Pro&threadId=\(threadID)&callbackPrompt=Continue+after+device+approval",
        "\(base)/browser/authorize/preview_browser",
        "\(base)/computer-use/shell/authorize/75000000-0000-4000-8000-000000000061?threadId=\(threadID)&callbackPrompt=Continue+after+shell+approval",
        "\(base)/connectors/github/connect?threadId=\(threadID)&callbackPrompt=Continue+after+connecting+GitHub",
        "\(base)/browser/actions/\(token)?threadId=\(threadID)&callbackPrompt=Continue+after+sign+in",
        "\(base)/browsers/\(threadID)",
        "\(base)/banking/access?reason=Inspect+recent+cloud+invoices&threadId=\(threadID)&callbackPrompt=Continue+banking+check",
        "https://app.link.com/approve/sp_preview_123",
        "\(base)/subscriptions/75000000-0000-4000-8000-000000000009/reset?idempotencyKey=75000000-0000-4000-8000-000000000010",
        "\(base)/?settings=billing&billingView=plans",
        "[release-bundle.zip](\(base)/artifacts/previewzip.zip)"
      ]
    }

    func close() {
      approvals.close()
      permissions.close()
      artifacts.close()
      _ = lifecycleTasks.close()
      try? graph.set(remoteLifetime, false)
      session.invalidateAndCancel()
      ChatCardsPreviewTransport.retire(host: host)
    }
  }
#endif

#if STAGING
  import Darwin
  import Foundation

  /// Isolated device check on the staging QA branch. Reads only a synthetic local database.
  @MainActor
  struct StartupListMeasurement: View {
    @State private var output = "Preparing local sample"
    @State private var detail = ""

    var body: some View {
      VStack(alignment: .leading, spacing: 16) {
        Text(verbatim: "Chat list · PR 58316").font(.headline)
        Text(verbatim: output).font(.system(.body, design: .monospaced))
          .accessibilityIdentifier("sample-summary")
        Text(
          verbatim:
            "Allocated heap before and after releasing the startup list. The displayed rows remain in memory."
        )
        .font(.caption).accessibilityIdentifier("sample-detail")
        .accessibilityValue(Text(verbatim: detail))
      }
      .padding()
      .task {
        do {
          try await runCheck()
        } catch {
          output = "Measurement failed \(error)"
        }
      }
    }

    private func heap() -> Int {
      var stats = malloc_statistics_t()
      malloc_zone_statistics(nil, &stats)
      return Int(stats.size_in_use)
    }

    private func footprint() -> (current: Int, peak: Int) {
      var info = task_vm_info_data_t()
      let capacity = MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride
      var count = mach_msg_type_number_t(capacity)
      let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) { data in
          task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), data, &count)
        }
      }
      guard result == KERN_SUCCESS else { return (-1, -1) }
      return (Int(info.phys_footprint), Int(info.ledger_phys_footprint_peak))
    }

    private func runCheck() async throws {
      guard let base = URL(string: "https://example.invalid") else { throw URLError(.badURL) }
      let env = ProcessInfo.processInfo.environment
      let mode = env["SEED_CHECK"] ?? "prepare"
      let sizes = [20, 1000, 5000]
      let total = Int(env["SEED_COUNT"] ?? "") ?? 1000
      guard sizes.contains(total) else { throw URLError(.badURL) }
      let client = APIClient(
        baseURL: base, clientVersion: "1",
        bearerToken: {
          throw URLError(.notConnectedToInternet)
        })
      for n in mode == "prepare" ? sizes : [total] {
        let scope = ChatCacheScope(apiBaseURL: base, userID: "fixture", workspaceID: "size-\(n)")
        let db = ChatCache(scope: scope, directory: FileManager.default.temporaryDirectory)
        if mode == "prepare" {
          let cursor = ChatCacheCursor(eventID: "snap-8000", seqID: 8000)
          let saved = try await db.replaceThreadList(
            snapshot: snapshot(n), cursor: cursor, events: [])
          guard saved else { throw URLError(.cannotCreateFile) }
        } else {
          try await measure(db, client: client, mode: mode, n: n)
        }
        await db.close()
      }
      if mode == "prepare" { output = "Ready 20 1000 5000" }
    }

    private func measure(_ db: ChatCache, client: APIClient, mode: String, n: Int) async throws {
      let sync = ChatSync(client: client, cache: db)
      let commands = ChatCommands(client: client, sync: sync)
      var results = [String]()
      var released = [Int]()
      var visible = 0
      let start = footprint()
      for index in 0..<16 {
        try Task.checkCancellation()
        let resources = WorkspaceResources(
          client: client, sync: sync, sleep: { try await Task.sleep(for: $0) })
        let list = ThreadListStore(
          client: client, sync: sync, commands: commands, resources: resources,
          didRefresh: { _ in }, didFail: { _ in })
        let generation = UUID()
        await list.restoreCached(forStartup: mode == "control" ? nil : generation)
        guard !list.threads.isEmpty else { throw URLError(.cannotDecodeRawData) }
        visible = list.threads.count
        let held = footprint()
        let value = heap()
        switch index % 3 {
        case 0: list.discardStartupList(for: generation)
        case 1: list.cancelRefresh()
        default: list.discardStartupList()
        }
        let dropped = heap()
        let after = footprint()
        guard list.threads.count == visible else { throw URLError(.cannotParseResponse) }
        if index > 0 { released.append(value - dropped) }
        let row = [index, value, dropped, held.current, after.current, after.peak, visible]
        results.append(row.map { String($0) }.joined(separator: ","))
        list.close()
        resources.close()
        await Task.yield()
      }
      let peak = footprint().peak
      let delta = Double(released.sorted()[released.count / 2]) / 1_048_576
      detail = (["\(mode),\(n),\(start.current),\(start.peak)"] + results).joined(separator: ";")
      output = """
        \(mode) · \(n) cached chats
        \(visible) rows retained
        15 trials + 1 warmup
        Median freed \(String(format: "%.3f", delta)) MiB
        Peak \(String(format: "%.2f", Double(peak) / 1_048_576)) MiB
        """
    }

    private func snapshot(_ n: Int) throws -> Data {
      var rows = [[String: Any]]()
      for i in 0..<n {
        let suffix = String(format: "%02d.%03d", i % 60, i % 777)
        let stamp = "2026-11-08T12:30:\(suffix)Z"
        var row: [String: Any] = [
          "id": String(format: "12345678-0000-4000-8000-%012d", i),
          "title": i % 9 == 0 ? "📋 计划清单 \(i)" : "Example thread \(i)",
          "createdAt": stamp, "updatedAt": stamp, "sortAt": stamp,
          "archived": i % 13 == 8, "hidden": i % 43 == 19, "muted": i % 23 == 3,
          "modelSettings": [String: Any](), "cloudBrowserEnabled": true
        ]
        if i % 5 == 4 { row["projectId"] = "p\(i % 7)" }
        if i % 41 == 0 {
          row["pinnedAt"] = stamp
          row["pinOrder"] = String(format: "a%06d", n - i)
        }
        rows.append(row)
      }
      let payload: [String: Any] = [
        "cacheFormat": "projectEvents", "chatThreads": rows, "latestEventId": "snap-8000",
        "latestSeqId": 8000
      ]
      return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }
  }
#endif
