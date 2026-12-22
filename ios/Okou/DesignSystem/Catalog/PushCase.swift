#if STAGING
  import Foundation
  import SwiftUI
  import UserNotifications

  /// Persist only the test selection. A SpringBoard notification launch has no Appium environment.
  struct PushCase: Sendable {
    static let current = PushCase()
    static let specURL = FileManager.default.temporaryDirectory.appending(
      path: "notification-test.txt")
    let spec: String
    let kind: String
    let count: Int
    let fresh: String
    let listWait: Int
    let messageWait: Int
    let index: Int
    let probes: Bool
    let seconds: Int
    var label: String { "Court \(index)" }

    private init() {
      let raw: String
      if let setting = ProcessInfo.processInfo.environment["NOTIFICATION_SAMPLE"] {
        raw = setting
      } else if FileManager.default.fileExists(atPath: Self.specURL.path) {
        do { raw = try String(contentsOf: Self.specURL, encoding: .utf8) } catch { raw = "" }
      } else {
        raw = ""
      }
      spec = raw
      let flags = raw.components(separatedBy: "-") + Array(repeating: "", count: 8)
      kind = flags[0]
      count = Int(flags[1]) ?? 0
      fresh = flags[2]
      listWait = Int(flags[3]) ?? 0
      messageWait = Int(flags[4]) ?? 0
      index = Int(flags[5]) ?? 0
      probes = flags[6] == "on"
      seconds = Int(flags[7]) ?? 5
    }

    private static let membership = FileManager.default.temporaryDirectory.appending(
      path: "notification-test-user.json")
    static func remember(user: String, workspace: String) {
      if current.kind == "login" {
        do {
          try JSONEncoder().encode([user, workspace]).write(
            to: membership, options: [.atomic, .completeFileProtection])
        } catch { return }
      }
    }

    var destination: [String: String]? {
      let member: [String]
      do {
        member = try JSONDecoder().decode([String].self, from: Data(contentsOf: Self.membership))
      } catch { return nil }
      guard member.count == 2
      else { return nil }
      return [
        "userId": member[0], "workspaceId": member[1], "threadId": StartupFixture.target,
        "runId": StartupFixture.run, "notificationId": "notification-\(index)"
      ]
    }

    @MainActor
    func schedule(offset: Int = 0) async throws {
      guard let destination, count > 0, index > 0 else {
        throw URLError(.userAuthenticationRequired)
      }
      let content = UNMutableNotificationContent()
      var values: [String: Any] = destination
      #if STAGING
        if kind == "system" {
          let env = ProcessInfo.processInfo.environment
          guard let thread = env["QA_LIVE_THREAD"], let run = env["QA_LIVE_RUN"] else {
            throw URLError(.badURL)
          }
          values["threadId"] = thread
          values["runId"] = run
          values["notificationId"] = "staging-\(index + offset)"
        }
      #endif
      values["version"] = 1
      content.userInfo = ["okou": values]
      guard NotificationDestination(userInfo: content.userInfo) != nil
      else { throw URLError(.cannotDecodeContentData) }
      let title = kind == "system" ? "Court \(index + offset)" : label
      content.title = title
      content.body = "Open tennis schedule"
      let trigger = UNTimeIntervalNotificationTrigger(
        timeInterval: TimeInterval(seconds + offset * 40), repeats: false)
      let request = UNNotificationRequest(identifier: title, content: content, trigger: trigger)
      try await UNUserNotificationCenter.current().add(request)
    }
  }

  /// Account setup, isolated SQLite data and permission prompts all run outside the timed samples.
  struct NotificationSetup: View {
    @State private var status = "Preparing"
    var body: some View {
      Text(verbatim: status).accessibilityIdentifier("qa-setup")
        .task {
          let sample = PushCase.current
          do {
            if sample.kind == "seed" {
              let center = UNUserNotificationCenter.current()
              let allowed = try await center.requestAuthorization(options: [.alert, .sound, .badge])
              let settings = await center.notificationSettings()
              for size in StartupFixture.sizes { try await StartupFixture.prepare(size) }
              status =
                "Seeded 20 1000 5000 permission \(allowed) alerts \(settings.alertSetting.rawValue)"
            } else if sample.kind == "system" {
              for offset in 0..<3 { try await sample.schedule(offset: offset) }
              status = "Queued \(sample.index)"
            } else if sample.kind == "prepare" {
              try await StartupFixture.prepare(sample.count)
              status = "Prepared \(sample.index)"
            } else if sample.kind == "cold" {
              if sample.fresh != "hit" { try await StartupFixture.prepare(sample.count) }
              try sample.spec.write(to: PushCase.specURL, atomically: true, encoding: .utf8)
              try await sample.schedule()
              status = "Scheduled \(sample.index)"
            } else {
              status = "Setup unavailable"
            }
          } catch { status = "Setup error \(error.localizedDescription)" }
        }
    }
  }
#endif
