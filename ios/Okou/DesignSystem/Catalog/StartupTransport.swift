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
      case "/api/chat-threads/events", "/api/projects/events":
        return #"{"events":[],"hasMore":false}"#
      case "/api/indicators":
        return """
          {"threads":{"\(StartupFixture.thread(1))":"unread"},\
          "unreadAt":{"\(StartupFixture.thread(1))":"2026-12-20T13:00:00.000Z"}}
          """
      case "/api/chat-threads/\(StartupFixture.target)/event-rows":
        return """
          {"rows":[],"cursor":{"lastEventId":"\(StartupFixture.lastEvent)","lastSeqId":2},"hasMore":false}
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
