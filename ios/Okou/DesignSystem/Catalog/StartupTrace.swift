#if STAGING
  import Darwin
  import SwiftUI
  import UIKit

  /// Only installed behind the pinned test row, never on the transcript or other rows.
  struct StartupMarker: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
      let view = StartupMarkerView()
      view.isUserInteractionEnabled = false
      return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
  }

  private final class StartupMarkerView: UIView {
    override func didMoveToWindow() {
      super.didMoveToWindow()
      if window != nil { StartupTrace.current.watch(self) }
    }
  }

  /// Display ticks proxy presentation. The first real button action is recorded independently.
  @MainActor
  final class StartupTrace: NSObject {
    static let current = StartupTrace()
    private var anchor: CFTimeInterval = 0
    private var app: CFTimeInterval = 0
    private var link: CADisplayLink?
    private weak var row: UIView?
    private weak var message: UIView?
    private var times: [String: Int] = [:]
    private var output: UILabel?

    func begin() {
      guard StartupFixture.probes else { return }
      app = CACurrentMediaTime()
      anchor = app
      // Use the system's own process start when it is available, and keep the app clock as well.
      var info = kinfo_proc()
      var size = MemoryLayout<kinfo_proc>.size
      var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
      if sysctl(&query, 4, &info, &size, nil, 0) == 0, size > 0 {
        let stamp = info.kp_proc.p_un.__p_starttime
        let start = Double(stamp.tv_sec) + Double(stamp.tv_usec) / 1_000_000
        let elapsed = Date().timeIntervalSince1970 - start
        if elapsed > 0 && elapsed < 20 { anchor = CACurrentMediaTime() - elapsed }
      }
      times["init"] = Int(((app - anchor) * 1_000_000).rounded())
      times["pid"] = Int(getpid())
      times["n"] = StartupFixture.size
      times["heat"] = ProcessInfo.processInfo.thermalState.rawValue
      times["lowPower"] = ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0
    }

    func record(_ name: String) {
      guard StartupFixture.probes, times[name] == nil else { return }
      times[name] = Int(((CACurrentMediaTime() - anchor) * 1_000_000).rounded())
    }

    func watch(_ view: UIView) {
      guard times["hit"] == nil else { return }
      row = view
      startTicks()
    }

    func watchMessage(_ cell: UICollectionViewCell) {
      guard StartupFixture.probes, times["tap"] != nil, times["message"] == nil else { return }
      message = cell
      record("cell")
      startTicks()
    }

    private func startTicks() {
      guard link == nil else { return }
      let timer = CADisplayLink(target: self, selector: #selector(frame))
      timer.add(to: .main, forMode: .common)
      link = timer
    }

    private func stopTicks() {
      link?.invalidate()
      link = nil
    }

    private func presentedFrame(_ view: UIView, in window: UIWindow) -> CGRect {
      if let layer = view.layer.presentation(), let root = window.layer.presentation() {
        return layer.convert(layer.bounds, to: root)
      }
      return view.convert(view.bounds, to: window)
    }

    @objc private func frame() {
      if CACurrentMediaTime() - app > 25 { stopTicks() }
      if times["tap"] != nil {
        if let message, let window = message.window, !message.isHidden, message.alpha > 0.5 {
          let rect = presentedFrame(message, in: window)
          guard rect.width > 10, rect.height > 5,
            rect.intersection(window.bounds).width >= rect.width * 0.90,
            rect.intersection(window.bounds).height >= rect.height * 0.75
          else { return }
          record("message")
          stopTicks()
          report(window)
        }
        return
      }
      guard let row, let window = row.window, !window.isHidden, !row.isHidden else { return }
      let rect = presentedFrame(row, in: window)
      guard rect.width > 10, rect.height > 5,
        window.bounds.contains(
          CGPoint(x: rect.midX, y: rect.midY))
      else { return }
      record("row")
      guard UIApplication.shared.applicationState == .active, window.isKeyWindow,
        let hit = window.hitTest(CGPoint(x: rect.midX, y: rect.midY), with: nil)
      else { return }
      var parent = row.superview
      while let owner = parent, owner !== window {
        if owner is UICollectionViewCell || owner is UITableViewCell {
          if hit === owner || hit.isDescendant(of: owner) {
            record("hit")
            times["inside"] = 1
          }
          break
        }
        parent = owner.superview
      }
      if times["hit"] != nil || times["fallback"] == nil {
        record("fallback")
        if times["hit"] != nil { stopTicks() }
        report(window)
      }
    }

    private func report(_ window: UIWindow) {
      let label = output ?? UILabel()
      label.isAccessibilityElement = true
      label.accessibilityIdentifier = "timing-result"
      label.accessibilityLabel = times["message"] == nil ? "List sample" : "Message sample"
      label.accessibilityValue = times.keys.sorted().map { "\($0)=\(times[$0] ?? 0)" }
        .joined(separator: ",")
      label.text = "QA  \(StartupFixture.size)   " + (times["message"] == nil ? "LIST" : "CHAT")
      label.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
      label.textColor = .secondaryLabel
      label.isUserInteractionEnabled = false
      label.frame = CGRect(x: 8, y: window.bounds.height - 22, width: 128, height: 15)
      if times["message"] != nil, let values = label.accessibilityValue {
        let file = FileManager.default.temporaryDirectory.appending(path: "timing-\(getpid()).txt")
        do {
          try Data(values.utf8).write(to: file, options: .atomic)
        } catch {
          label.text = "Read live result"
        }
      }
      if label.superview == nil {
        window.addSubview(label)
        output = label
      }
    }
  }
#endif
