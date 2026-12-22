#if STAGING
  import Darwin
  import UIKit

  /// Monotonic on-device intervals. For a terminated app, also sample its kernel process start.
  @MainActor
  final class PushClock: NSObject {
    static let current = PushClock()
    private var zero: CFTimeInterval = 0
    private var link: CADisplayLink?
    private weak var message: UIView?
    private var times: [String: Int] = [:]
    private var output: UILabel?
    private var scheduled = false
    private let sample = PushCase.current

    func begin() {
      guard sample.probes else { return }
      let now = CACurrentMediaTime()
      zero = now
      var info = kinfo_proc()
      var size = MemoryLayout<kinfo_proc>.size
      var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
      if sysctl(&query, 4, &info, &size, nil, 0) == 0, size > 0 {
        let stamp = info.kp_proc.p_un.__p_starttime
        let start = Double(stamp.tv_sec) + Double(stamp.tv_usec) / 1_000_000
        let elapsed = Date().timeIntervalSince1970 - start
        if elapsed > 0 && elapsed < 20 { zero = CACurrentMediaTime() - elapsed }
      }
      times["init"] = Int(((now - zero) * 1_000_000).rounded())
      times["pid"] = Int(getpid())
      times["n"] = sample.count
      times["index"] = sample.index
      times["heat"] = ProcessInfo.processInfo.thermalState.rawValue
      times["low"] = ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0
    }

    func mark(_ key: String, at time: CFTimeInterval = CACurrentMediaTime()) {
      guard sample.probes, times[key] == nil else { return }
      times[key] = Int(((time - zero) * 1_000_000).rounded())
      if key == "callback" {
        times["hot"] = ProcessInfo.processInfo.thermalState.rawValue
        Task { @MainActor in
          try? await Task.sleep(for: .seconds(2.5))
          if times["message"] == nil { display("Trace") }
        }
      }
      if key == "refresh" && times["message"] != nil { display("Opened") }
    }

    func attempt(loading: Bool) {
      if loading {
        mark(times["waiting"] == nil ? "waiting" : "again")
      } else {
        mark("permitted")
      }
    }

    func ready() async {
      mark("refresh")
      guard sample.kind == "warm", !scheduled else { return }
      scheduled = true
      do {
        try await sample.schedule()
        display("Scheduled")
      } catch { display("Scheduling error") }
    }

    func watch(_ cell: UICollectionViewCell) {
      guard sample.probes, times["callback"] != nil, times["message"] == nil else { return }
      message = cell
      mark("cell")
      guard link == nil else { return }
      let timer = CADisplayLink(target: self, selector: #selector(frame))
      timer.add(to: .main, forMode: .common)
      link = timer
    }
    @objc private func frame() {
      if CACurrentMediaTime() - zero > 120 {
        link?.invalidate()
        link = nil
        return
      }
      guard let message, let window = message.window, !message.isHidden, message.alpha > 0.5 else {
        return
      }
      let rect: CGRect
      if let layer = message.layer.presentation(), let root = window.layer.presentation() {
        rect = layer.convert(layer.bounds, to: root)
      } else {
        rect = message.convert(message.bounds, to: window)
      }
      guard rect.width > 10, rect.height > 5,
        rect.intersection(window.bounds).width >= rect.width * 0.90,
        rect.intersection(window.bounds).height >= rect.height * 0.75
      else { return }
      mark("visible")
      guard times["opened"] != nil else { return }
      mark("message")
      link?.invalidate()
      link = nil
      display("Opened")
    }

    private func display(_ status: String) {
      guard
        let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
          .flatMap(\.windows).first(where: \.isKeyWindow)
      else { return }
      let label = output ?? UILabel()
      label.isAccessibilityElement = true
      label.accessibilityIdentifier = "notification-measure"
      label.accessibilityLabel = "\(status) \(sample.index)"
      label.accessibilityValue = times.keys.sorted().map { "\($0)=\(times[$0] ?? 0)" }.joined(
        separator: ",")
      label.text = "QA \(status) \(sample.index)"
      label.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
      label.textColor = .secondaryLabel
      label.isUserInteractionEnabled = false
      label.frame = CGRect(x: 8, y: window.bounds.height - 23, width: 145, height: 16)
      if label.superview == nil {
        window.addSubview(label)
        output = label
      }
    }
  }
#endif
