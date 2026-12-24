import AppKit
import SwiftUI
import Foundation
import XCTest

@testable import OkouCore

private final class InventoryServer: @unchecked Sendable {
  struct State {
    var devices: [RemoteDeviceDirectory.DevicesElement] = []
    var directories = 0
    var checks: [String] = []
    var holdChecks = false
    var cancelled: Set<String> = []
  }

  private let lock = NSLock()
  private var state = State()
  var snapshot: State { lock.withLock { state } }

  func update(_ change: (inout State) -> Void) {
    lock.withLock { change(&state) }
  }
}

private let server = InventoryServer()

private final class InventoryAPI: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {
    server.update { $0.cancelled.insert(request.url!.lastPathComponent) }
  }

  override func startLoading() {
    guard let path = request.url?.path else { return XCTFail("Missing URL") }
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test")
    let state = server.snapshot
    if path == "/api/remote-devices/directory" {
      server.update { $0.directories += 1 }
      reply(RemoteDeviceDirectory(devices: state.devices))
    } else if let device = state.devices.first(where: { path == "/api/computer-use/hosts/\($0.id)" }
    ) {
      server.update { $0.checks.append(device.id) }
      if !state.holdChecks {
        reply(ComputerPresence(id: device.id, osVersion: "macOS", status: .online, lastSeenAt: ""))
      }
    } else {
      XCTFail("Unexpected request for \(path)")
    }
  }

  func reply(_ body: some Encodable) {
    let response = HTTPURLResponse(
      url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: try! JSONEncoder().encode(body))
    client?.urlProtocolDidFinishLoading(self)
  }
}

@MainActor
final class ComputerInventoryTests: XCTestCase {
  private var checks: [String] { server.snapshot.checks }
  private var directories: Int { server.snapshot.directories }

  private func device(_ name: String, shared: Bool = false) -> RemoteDeviceDirectory.DevicesElement
  {
    let id = UUID().uuidString.lowercased()
    return .init(
      id: id, displayName: name, accessAllowed: false, accessExpiresAt: nil,
      connections: [.init(id: id, kind: .desktop, displayName: name, lastSeenAt: nil)],
      sharedWithMe: shared)
  }

  private func client() -> ComputerClient {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [InventoryAPI.self]
    return ComputerClient(
      api: APIClient(
        baseURL: URL(string: "https://inventory.test")!, version: "1",
        session: URLSession(configuration: config)),
      version: "1", helper: URL(fileURLWithPath: "/unused"), token: { _ in "test" },
      reverify: { XCTFail("Unexpected verification prompt") })
  }

  private func waitFor(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
    while !condition() {
      guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  func testSearchAndStatusFiltersReadOnlyNeededHostsAndReuseFreshResults() async throws {
    let local = device("This Mac")
    let selected = device("Studio")
    let row = device("Main office")
    let distant = device("Back office")
    let hidden = device("Home")
    let shared = device("Shared office", shared: true)
    server.update { $0 = .init(devices: [local, selected, row, distant, hidden, shared]) }
    let list = ComputerInventory()
    defer { list.stop() }
    list.display(query: "", filter: .all, rows: [row.id, shared.id])
    list.start(client(), excluding: local.id)
    try await waitFor { !list.loading }
    XCTAssertEqual(list.selection, selected.id)
    XCTAssertEqual(checks.sorted(), [selected.id, row.id].sorted())

    let firstChecks = checks
    list.display(query: "office", filter: .online, rows: [row.id])
    try await waitFor { !list.loading }
    XCTAssertEqual(checks, firstChecks + [distant.id])
    XCTAssertEqual(list.selection, selected.id)
    XCTAssertEqual(directories, 1)

    server.update { $0.devices = [local, hidden, shared] }
    list.display(query: "", filter: .all, rows: [])
    list.reload()
    try await waitFor { !list.loading }
    XCTAssertEqual(directories, 2)
    XCTAssertEqual(list.selection, hidden.id)
    XCTAssertEqual(list.presence.keys.sorted(), [hidden.id])
    XCTAssertEqual(checks.count, 4)
  }

  func testHiddenSelectionStaysLiveAndSharedFilterSkipsUnrelatedComputers() async throws {
    let selected = device("Studio")
    let match = device("Office")
    let other = device("Home")
    let shared = device("Shared office", shared: true)
    server.update { $0 = .init(devices: [selected, match, other, shared]) }
    let list = ComputerInventory()
    defer { list.stop() }
    list.display(query: "office", filter: .shared, rows: [shared.id])
    list.start(client(), excluding: nil)
    try await waitFor { !list.loading }
    XCTAssertEqual(checks, [selected.id])
    XCTAssertEqual(list.selection, selected.id)
    list.display(query: "office", filter: .offline, rows: [])
    try await waitFor { !list.loading }
    XCTAssertEqual(checks, [selected.id, match.id])
    XCTAssertEqual(list.selection, selected.id)
    XCTAssertEqual(directories, 1)
  }

  func testHidingCancelsInflightWorkAndReopeningChecksSelectionAndSearchRows() async throws {
    let devices = (1...18).map { device("Mac \($0)") }
    let client = client()
    let list = ComputerInventory()
    defer { list.stop() }
    server.update { $0 = .init(devices: devices, holdChecks: true) }
    list.display(query: "", filter: .online, rows: [])
    list.start(client, excluding: nil)
    try await waitFor { self.checks.count >= 4 }
    list.stop()
    list.reload()
    list.display(query: "Mac 18", filter: .all, rows: [devices[17].id])
    try await waitFor { server.snapshot.cancelled.isSuperset(of: self.checks) }
    XCTAssertEqual(checks.count, 4)
    XCTAssertTrue(list.presence.isEmpty)

    server.update { $0.holdChecks = false }
    list.start(client, excluding: nil)
    try await waitFor { !list.loading }
    XCTAssertEqual(directories, 2)
    XCTAssertEqual(list.selection, devices[0].id)
    XCTAssertEqual(checks.dropFirst(4).sorted(), [devices[0].id, devices[17].id].sorted())
    XCTAssertEqual(list.presence[devices[0].id]?.status, .online)
    XCTAssertEqual(list.presence[devices[17].id]?.status, .online)
  }
}

// One-off comparison for #59243. Use the HTTP fixtures above and both versions
// of the sidebar with passive geometry observers in an isolated macOS window.
@MainActor
private final class SidebarFrames {
  var search: CGRect = .zero
  var group: CGRect = .zero
  var row: CGRect = .zero
}

private struct VerificationPane: View {
  let inventory: ComputerInventory
  let frames: SidebarFrames
  let patched: Bool
  let directory = InactiveViewer()
  struct InactiveViewer {
    func disconnect() { XCTFail("The geometry check must not change selection") }
  }
  @State private var query = ""
  @State private var visibleRows: Set<String> = []
  @State private var filter: ComputerDirectory.Filter = .all
  @State private var collapsed: Set<Bool> = []

  var body: some View {
    let all = ComputerDirectory(inventory.computers, presence: inventory.presence, query: "")
    let selected = all.selected(inventory.selection)
    HStack(spacing: 0) {
      if patched {
        sidebar(selected: selected)
      } else {
        baseline(selected: selected)
      }
      Divider()
      Color.white
    }
  }

  private func baseline(selected: RemoteComputer?) -> some View {
    let list = ComputerDirectory(inventory.computers, presence: inventory.presence, query: query)
    let items = list.matching(filter)
    return VStack(spacing: 12) {
      HStack(spacing: 8) {
        HStack {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField("Find computers", text: $query).textFieldStyle(.plain)
          if !query.isEmpty {
            Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
              .labelStyle(.iconOnly).buttonStyle(.borderless)
          }
        }
        .padding(8)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).stroke(.quaternary) }
        Menu {
          Picker("Status", selection: $filter) {
            ForEach(ComputerDirectory.Filter.allCases, id: \.self) { item in
              Text(item == .all ? "All" : item.rawValue).tag(item)
            }
          }.pickerStyle(.inline).labelsHidden()
        } label: {
          Label(
            "Filter computers",
            systemImage: filter == .all
              ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
        }.labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden)
          .fixedSize().help(filter == .all ? "Filter computers" : filter.rawValue)
      }
      .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.search = $0 }
      if inventory.failed {
        Text("Couldn’t load computers. Check your connection and try again.").font(.callout)
          .foregroundStyle(.secondary)
      }
      ScrollView {
        VStack(alignment: .leading, spacing: 3) {
          if items.isEmpty && (!query.isEmpty || filter != .all) {
            if inventory.loading {
              ProgressView("Checking computers…").controlSize(.small)
            } else {
              Text("No matching computers").foregroundStyle(.secondary)
              Button("Clear filters") {
                query = ""
                filter = .all
              }
            }
          }
          ForEach([false, true], id: \.self) { shared in
            let members = items.filter { $0.shared == shared }
            if !members.isEmpty {
              groupHeader(shared: shared, count: members.count)
              if !collapsed.contains(shared) {
                ForEach(members) { computer in
                  row(
                    computer, active: selected?.id == computer.id, status: list.status(of: computer)
                  )
                }
              }
            }
          }
        }
      }
    }
    .padding(.horizontal, 12).padding(.top, 20).frame(width: 244)
  }

  private func sidebar(selected: RemoteComputer?) -> some View {
    let list = ComputerDirectory(inventory.computers, presence: inventory.presence, query: query)
    let items = list.matching(filter)
    let contentInset: CGFloat = 12
    return VStack(spacing: 12) {
      HStack(spacing: 8) {
        HStack {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField("Find computers", text: $query).textFieldStyle(.plain)
          if !query.isEmpty {
            Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
              .labelStyle(.iconOnly).buttonStyle(.borderless)
          }
        }
        .padding(8)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).stroke(.quaternary) }
        Menu {
          Picker("Status", selection: $filter) {
            ForEach(ComputerDirectory.Filter.allCases, id: \.self) { item in
              Text(item == .all ? "All" : item.rawValue).tag(item)
            }
          }.pickerStyle(.inline).labelsHidden()
        } label: {
          Label(
            "Filter computers",
            systemImage: filter == .all
              ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
        }.labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden)
          .fixedSize().help(filter == .all ? "Filter computers" : filter.rawValue)
      }
      .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.search = $0 }
      .padding(.horizontal, contentInset)
      if inventory.failed {
        Text("Couldn’t load computers. Check your connection and try again.").font(.callout)
          .foregroundStyle(.secondary)
          .padding(.horizontal, contentInset)
      }
      ScrollView {
        VStack(alignment: .leading, spacing: 3) {
          if items.isEmpty && (!query.isEmpty || filter != .all) {
            if inventory.loading {
              ProgressView("Checking computers…").controlSize(.small)
            } else {
              Text("No matching computers").foregroundStyle(.secondary)
              Button("Clear filters") {
                query = ""
                filter = .all
              }
            }
          }
          ForEach([false, true], id: \.self) { shared in
            let members = items.filter { $0.shared == shared }
            if !members.isEmpty {
              groupHeader(shared: shared, count: members.count)
              if !collapsed.contains(shared) {
                ForEach(members) { computer in
                  row(
                    computer, active: selected?.id == computer.id, status: list.status(of: computer)
                  )
                }
              }
            }
          }
        }
        .padding(.horizontal, contentInset)
      }
    }
    .padding(.top, 20).frame(width: 244)
  }

  private func groupHeader(shared: Bool, count: Int) -> some View {
    Button {
      if !collapsed.insert(shared).inserted { collapsed.remove(shared) }
    } label: {
      HStack(spacing: 6) {
        Image(systemName: collapsed.contains(shared) ? "chevron.right" : "chevron.down")
          .font(.caption2).frame(width: 10)
        Text(shared ? "Shared with me" : "My computers")
        Spacer()
        Text(count, format: .number)
      }
      .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
      .padding(.horizontal, 8).padding(.top, 12).padding(.bottom, 6).contentShape(Rectangle())
    }.buttonStyle(.plain)
      .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.group = $0 }
      .accessibilityValue(collapsed.contains(shared) ? "Collapsed" : "Expanded")
  }

  private func row(_ computer: RemoteComputer, active: Bool, status: ComputerDirectory.Filter)
    -> some View
  {
    Button {
      guard !active else { return }
      directory.disconnect()
      inventory.selection = computer.id
    } label: {
      HStack(spacing: 12) {
        ComputerIcon(computer: computer, size: 25).frame(width: 36)
        VStack(alignment: .leading, spacing: 4) {
          Text(computer.name).fontWeight(.medium).lineLimit(1).help(computer.name)
          ComputerStatus(status: status, loading: inventory.loading)
        }
        Spacer(minLength: 0)
      }
      .padding(10).contentShape(Rectangle())
      .background(.primary.opacity(active ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 10))
    }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
      .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { if active { frames.row = $0 } }
      .onGeometryChange(for: Bool.self) { row in
        row.bounds(of: .scrollView)?.intersects(CGRect(origin: .zero, size: row.size)) == true
      } action: { inView in
        if inView { visibleRows.insert(computer.id) } else { visibleRows.remove(computer.id) }
      }
      .onDisappear { visibleRows.remove(computer.id) }
  }
}

private struct ComputerIcon: View {
  let computer: RemoteComputer
  let size: CGFloat

  var body: some View {
    let name = computer.name
    let symbol =
      name.localizedCaseInsensitiveContains("book")
      ? "laptopcomputer"
      : (computer.isMac && name.localizedCaseInsensitiveContains("mini")
        ? "macmini"
        : (computer.isMac ? "desktopcomputer" : "server.rack"))
    Image(systemName: symbol).font(.system(size: size)).symbolRenderingMode(.hierarchical)
      .foregroundStyle(.secondary).accessibilityHidden(true)
  }
}

private struct ComputerStatus: View {
  let status: ComputerDirectory.Filter
  let loading: Bool

  var body: some View {
    HStack(spacing: 5) {
      if status == .shared {
        Image(systemName: "person.2")
      } else {
        Circle().fill(status == .online ? Color.green : .secondary).frame(width: 7, height: 7)
      }
      Text(status == .unknown && loading ? "Checking…" : status.rawValue)
    }.foregroundStyle(.secondary).font(.caption)
  }
}

extension ComputerInventoryTests {
  private struct Snapshot {
    let scroll: CGRect
    let scroller: CGRect
    let search: CGRect
    let group: CGRect
    let row: CGRect
  }

  private func descendants(_ view: NSView) -> [NSView] {
    [view] + view.subviews.flatMap { descendants($0) }
  }

  private func measure(
    patched: Bool, style: NSScroller.Style, inventory: ComputerInventory
  ) async throws -> [Snapshot] {
    let frames = SidebarFrames()
    let content = NSHostingView(
      rootView: VerificationPane(inventory: inventory, frames: frames, patched: patched))
    content.sizingOptions = []
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 840, height: 580),
      styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentMinSize = NSSize(width: 840, height: 580)
    window.contentView = content
    window.orderFront(nil)
    defer { window.close() }
    var results: [Snapshot] = []
    for size in [NSSize(width: 840, height: 580), NSSize(width: 1160, height: 620)] {
      window.setContentSize(size)
      window.displayIfNeeded()
      content.layoutSubtreeIfNeeded()
      defer { print("Window requested=\(size) rendered=\(content.bounds.size)") }
      try await waitFor { content.bounds.size == size }
      defer { print("Native scroll views: \(descendants(content).compactMap { $0 as? NSScrollView }.map { String(describing: $0.frame) })") }
      try await waitFor {
        self.descendants(content).contains {
          guard let scroll = $0 as? NSScrollView else { return false }
          return scroll.hasVerticalScroller && (scroll.documentView?.frame.height ?? 0) > size.height
        }
      }
      let scroll = try XCTUnwrap(
        descendants(content).compactMap { $0 as? NSScrollView }.first {
          $0.hasVerticalScroller && ($0.documentView?.frame.height ?? 0) > size.height
        })
      scroll.scrollerStyle = style
      scroll.contentView.scroll(to: NSPoint(x: 0, y: 120))
      scroll.reflectScrolledClipView(scroll.contentView)
      scroll.flashScrollers()
      content.layoutSubtreeIfNeeded()
      defer {
        print("Layout: window=\(content.bounds) search=\(frames.search) group=\(frames.group) row=\(frames.row) visible=\(scroll.contentView.bounds) content=\(scroll.contentSize) style=\(scroll.scrollerStyle.rawValue)")
      }
      try await waitFor {
        frames.row.width > 0 && frames.group.width > 0 && frames.search.width > 0
          && scroll.contentView.bounds.minY > 0 && content.bounds.size == size
          && abs(frames.row.width - scroll.contentSize.width + (patched ? 24 : 0)) <= 1
      }
      let vertical = try XCTUnwrap(scroll.verticalScroller)
      XCTAssertEqual(scroll.scrollerStyle, style)
      XCTAssertGreaterThan(vertical.frame.width, 0)
      XCTAssertGreaterThan(vertical.frame.height, 0)
      XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
      let rect = scroll.convert(scroll.bounds, to: content)
      let track = vertical.convert(vertical.bounds, to: content)
      let snapshot = Snapshot(scroll: rect, scroller: track, search: frames.search,
        group: frames.group, row: frames.row)
      print("Computers sidebar 59243 patched=\(patched) style=\(style.rawValue) size=\(size) \(snapshot)")
      XCTAssertEqual(rect.minX, patched ? 0 : 12, accuracy: 0.5)
      XCTAssertEqual(rect.maxX, patched ? 244 : 232, accuracy: 0.5)
      XCTAssertEqual(track.maxX, rect.maxX, accuracy: 1)
      XCTAssertEqual(frames.search.minX, 12, accuracy: 0.5)
      XCTAssertEqual(frames.row.minX, 12, accuracy: 0.5)
      XCTAssertEqual(frames.group.minX, 12, accuracy: 0.5)
      results.append(snapshot)
    }
    return results
  }

  private func compare(_ style: NSScroller.Style) async throws {
    _ = NSApplication.shared
    let devices = (1...40).map { device("Office Mac \($0)") }
    server.update { $0 = .init(devices: devices) }
    let inventory = ComputerInventory()
    defer { inventory.stop() }
    inventory.start(client(), excluding: nil)
    try await waitFor { !inventory.loading && inventory.computers.count == devices.count }
    let original = try await measure(patched: false, style: style, inventory: inventory)
    let updated = try await measure(patched: true, style: style, inventory: inventory)
    XCTAssertEqual(original.count, 2)
    XCTAssertEqual(updated.count, 2)
    for (before, after) in zip(original, updated) {
      XCTAssertEqual(after.scroller.maxX - before.scroller.maxX, 12, accuracy: 0.5)
      XCTAssertEqual(after.scroll.width - before.scroll.width, 24, accuracy: 0.5)
      XCTAssertEqual(before.search.width, after.search.width, accuracy: 0.5)
      XCTAssertEqual(before.group.width, after.group.width, accuracy: 0.5)
      XCTAssertEqual(before.row.width, after.row.width, accuracy: 0.5)
    }
    XCTAssertGreaterThan(updated[1].scroll.height, updated[0].scroll.height)
    if let path = ProcessInfo.processInfo.environment["GITHUB_STEP_SUMMARY"] {
      let label = style == .overlay ? "Overlay" : "Always visible"
      var summary = "### Computers sidebar · " + label + "\n\n"
      summary += "| Window (pt) | Scroll width | Track right edge | Search x | Group x | Selected row x | Selected row width |\n"
      summary += "|---|---|---|---|---|---|---|\n"
      for i in original.indices {
        let a = original[i]
        let b = updated[i]
        let size = i == 0 ? "840 × 580" : "1160 × 620"
        let pairs = [(a.scroll.width,b.scroll.width), (a.scroller.maxX,b.scroller.maxX),
          (a.search.minX,b.search.minX), (a.group.minX,b.group.minX), (a.row.minX,b.row.minX),
          (a.row.width,b.row.width)]
        let values = pairs.map { "\($0.0) → \($0.1)" }.joined(separator: " | ")
        summary += "| \(size) | \(values) |\n"
      }
      let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
      defer { try? file.close() }
      try file.seekToEnd()
      try file.write(contentsOf: Data((summary + "\n").utf8))
    }
  }

  func testComputersSidebarMovesOverlayScrollbarTwelvePointsAndKeepsRowsAlignedAfterResize() async throws {
    try await compare(.overlay)
  }

  func testComputersSidebarMovesAlwaysVisibleScrollbarTwelvePointsAndKeepsRowsAlignedAfterResize() async throws {
    try await compare(.legacy)
  }
}
