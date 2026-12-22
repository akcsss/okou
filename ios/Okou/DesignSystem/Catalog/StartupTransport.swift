#if STAGING
  import Foundation

  /// No workspace traffic leaves the phone. All measured list and message tails are unchanged.
  final class StartupTransport: URLProtocol, @unchecked Sendable {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      guard let url = request.url, url.host() == "launch-sample.invalid" else {
        client?.urlProtocol(self, didFailWithError: URLError(.badURL))
        return
      }
      let text = reply(url.path)
      let wait = delay(url)
      if wait > 0 {
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(wait)) { [weak self] in
          self?.respond(url, text: text)
        }
      } else {
        respond(url, text: text)
      }
    }

    private func delay(_ url: URL) -> Int {
      if url.path == "/api/chat-threads/events" { return PushCase.current.listWait }
      if url.path.hasSuffix("/event-rows") && sequence("sinceSeqId") < 3 {
        return PushCase.current.messageWait
      }
      return 0
    }

    private func sequence(_ key: String) -> Int {
      guard let url = request.url,
        let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
          .first(where: { $0.name == key })?.value
      else { return 0 }
      return Int(raw) ?? 0
    }

    private func respond(_ url: URL, text: String?) {
      guard
        let response = HTTPURLResponse(
          url: url, statusCode: text == nil ? 403 : 200, httpVersion: "HTTP/1.1",
          headerFields: ["Content-Type": "application/json"])
      else {
        client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
        return
      }
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(
        self, didLoad: Data((text ?? #"{"error":{"message":"Offline fixture"}}"#).utf8))
      client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    private func reply(_ path: String) -> String? {
      switch path {
      case "/api/ios-push-registrations": return #"{}"#
      case "/api/ios-notifications/reconcile":
        return #"{"unreadCount":1,"badgeCount":0,"removeIdentifiers":[]}"#
      case "/api/chat-threads/events":
        if StartupFixture.missing, sequence("sinceSeqId") == 8000 {
          return """
            {"events":[{"id":"52000000-0000-4000-8000-000000008001","seqId":8001,"kind":"created",\
            "chatThreadId":"\(StartupFixture.target)","title":"Tennis schedule","selectedModel":"auto",\
            "createdAt":"2026-12-20T12:31:00.000Z"}],"hasMore":false}
            """
        }
        return #"{"events":[],"hasMore":false}"#
      case "/api/projects/events":
        return #"{"events":[],"hasMore":false}"#
      case "/api/indicators":
        return """
          {"threads":{"\(StartupFixture.thread(1))":"unread"},\
          "unreadAt":{"\(StartupFixture.thread(1))":"2026-12-20T13:00:00.000Z"}}
          """
      case "/api/chat-threads/\(StartupFixture.target)/event-rows":
        let last = sequence("sinceSeqId")
        let records = (1...3).filter { $0 > last }.map {
          String(data: StartupFixture.event($0).data, encoding: .utf8) ?? "null"
        }.joined(separator: ",")
        return """
          {"rows":[\(records)],"cursor":{"lastEventId":"\(StartupFixture.lastEvent)","lastSeqId":3},"hasMore":false}
          """
      case "/api/projects/snapshot":
        let projects = ["Match analysis", "Practice", "Equipment"].enumerated().map { index, name in
          """
          {"id":"\(StartupFixture.project(index))","name":"\(name)",\
          "createdAt":"2026-12-20T09:00:0\(index).000Z","updatedAt":"2026-12-20T09:00:0\(index).000Z"}
          """
        }
        return """
          {"latestEventId":null,"latestSeqId":0,"projects":[\(projects.joined(separator: ","))]}
          """
      case "/api/chat/events/catch-up":
        return catchUp()
      case "/api/chat-thread-drafts": return #"{"draftThreadIds":[]}"#
      case "/api/feed/summary": return #"{"hasUnread":false}"#
      case "/api/feature-switches/enabled": return #"{"enabled":[]}"#
      case "/api/v2/models":
        return """
          {"preference":{"selectedModel":null,"serviceTier":null,"modelSettings":{},"selectedImageModel":null},\
          "models":[{"id":"auto","name":"Okou","provider":"built-in"}]}
          """
      case "/api/chat-threads/\(StartupFixture.target)/metadata":
        return """
          {"id":"\(StartupFixture.target)","computerUseHostId":null,"cloudBrowserEnabled":false}
          """
      case "/api/chat-drafts/composer", "/api/chat-threads/\(StartupFixture.target)/composer-draft":
        return #"{"draftUserMessage":null,"draftAttachments":null}"#
      case "/api/chat-threads/\(StartupFixture.target)/mark-read":
        return #"{"lastReadAt":"2026-12-20T13:01:00.000Z"}"#
      case "/api/chat-threads/\(StartupFixture.target)/usage":
        return #"{"runs":[]}"#
      case "/api/chat-threads/\(StartupFixture.target)":
        return #"{}"#
      default: return nil
      }
    }

    private func catchUp() -> String? {
      var body = request.httpBody ?? Data()
      if body.isEmpty, let stream = request.httpBodyStream {
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
          let count = stream.read(&buffer, maxLength: buffer.count)
          if count <= 0 { break }
          body.append(contentsOf: buffer.prefix(count))
        }
      }
      guard let pairs = try? JSONSerialization.jsonObject(with: body) as? [[Any]] else {
        return nil
      }
      let ids = pairs.compactMap { $0.first as? String }
      let events = ids.map { "\"\($0)\":[]" }.joined(separator: ",")
      return "{\"events\":{\(events)},\"notFoundThreads\":[]}"
    }
  }
#endif
