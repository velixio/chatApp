import AppCore
import Observation
import SwiftUI

/// What the chat screen counts in debug builds, to find a redraw, scroll or layout loop. UI tests read the numbers
/// from the `chat.debug.counters` element; a background heartbeat also writes them to a file, which
/// `scripts/test-ios.sh` prints when the app stops answering. In release builds every call here does nothing.
enum ChatDebug {
    enum Counter: String, CaseIterable {
        /// The message list was built again (`ChatView.messages`).
        case listBody
        case rowAppear
        case rowDisappear
        case newestAppear
        case newestDisappear
        /// "The newest message is on screen" really changed.
        case atBottomChange
        case loadOlder
        case syncHistory
        /// Scrolls the screen asked for: to the end, to the unread marker, to keep the place after an older page, to a message.
        case scrollBottom
        case scrollMarker
        case scrollKeep
        case scrollJump
        /// The list was built again because scrolling to the end did not bring the newest message on screen.
        case listRebuild
        /// A bubble's width layout was asked for its size, and to place its bubble.
        case layoutSize
        case layoutPlace
        /// The list moved or changed its height (counted only with `-chatScrollProbe`).
        case listMoves
    }

    #if DEBUG
    static let counters = DebugCounters(names: Counter.allCases.map(\.rawValue), traceCapacity: 24,
                                         channelCapacities: [ChatDebug.rowHeightChannel: 400])
    /// The trace channel of `-chatScrollProbe` row heights; it keeps 400 entries so a row that flips shows up.
    static let rowHeightChannel = "row height"
    /// `-chatScrollProbe`: also trace where the list is and how tall it is.
    static let probesScroll: Bool = ProcessInfo.processInfo.arguments.contains("-chatScrollProbe")
    static let fileName = "chat-debug-counters.txt"
    #endif

    static func count(_ counter: Counter) {
        #if DEBUG
        counters.add(counter.rawValue)
        #endif
    }

    /// One layout call of a bubble: the size offered and the size answered ("nil" for a side that was not given).
    static func layout(_ counter: Counter, id: String, offered: ProposedViewSize, answer: CGSize) {
        #if DEBUG
        counters.add(counter.rawValue)
        let width: Double = offered.width.map { Double($0) } ?? .nan
        let height: Double = offered.height.map { Double($0) } ?? .nan
        counters.trace(counter.rawValue, label: id, width, height, Double(answer.width), Double(answer.height))
        #endif
    }
}

#if DEBUG
/// Passes the counters on: to the screen for UI tests, and to a file in the app's temporary folder.
@MainActor @Observable
final class ChatDebugMonitor {
    static let shared = ChatDebugMonitor()
    /// The counters as last passed on (up to a quarter of a second behind).
    private(set) var summary: String = ""
    @ObservationIgnored private var heartbeat: DebugHeartbeat?

    func start() {
        guard heartbeat == nil else { return }
        let file: URL = FileManager.default.temporaryDirectory.appendingPathComponent(ChatDebug.fileName)
        heartbeat = DebugHeartbeat(counters: ChatDebug.counters, file: file) { text in
            Task { @MainActor in ChatDebugMonitor.shared.publish(text) }
        }
    }

    private func publish(_ text: String) {
        if summary != text { summary = text }
    }
}

/// Invisible elements for UI tests: how often the scroll button's action ran, and the chat counters.
struct ChatDebugElements: View {
    let scrollTaps: Int

    var body: some View {
        VStack(spacing: 0) {
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: "Scroll button taps"))
                .accessibilityValue(Text(verbatim: "\(scrollTaps)"))
                .accessibilityIdentifier("chat.debug.scrollTaps")
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: "Chat counters"))
                .accessibilityValue(Text(verbatim: ChatDebugMonitor.shared.summary))
                .accessibilityIdentifier("chat.debug.counters")
        }
        .onAppear { ChatDebugMonitor.shared.start() }
    }
}

/// With `-chatScrollProbe`: records where the message list is and how tall it is, whenever either changes.
/// It only reads the geometry; nothing on screen depends on it.
struct ChatScrollProbe: View {
    var body: some View {
        if ChatDebug.probesScroll {
            GeometryReader { geometry in
                Self.record(geometry.frame(in: .global))
            }
        }
    }

    private static func record(_ frame: CGRect) -> Color {
        ChatDebug.counters.add(ChatDebug.Counter.listMoves.rawValue)
        ChatDebug.counters.trace("list top and height", Double(frame.minY), Double(frame.height))
        return Color.clear
    }
}
/// With `-chatScrollProbe`: records one row's height whenever it changes (not on every pass). Reads geometry only.
struct RowHeightProbe: View {
    let id: String

    var body: some View {
        if ChatDebug.probesScroll {
            GeometryReader { geometry in
                Self.record(id, geometry.size.height)
            }
        }
    }

    private static let last = LastHeights()

    private final class LastHeights: @unchecked Sendable {
        private let lock = NSLock()
        private var heights: [String: Double] = [:]
        func changed(_ id: String, _ height: Double) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if let old = heights[id], abs(old - height) < 0.05 { return false }
            heights[id] = height
            return true
        }
    }

    private static func record(_ id: String, _ height: CGFloat) -> Color {
        if last.changed(id, Double(height)) {
            ChatDebug.counters.trace(ChatDebug.rowHeightChannel, label: id, Double(height))
        }
        return Color.clear
    }
}
#endif

extension View {
    /// Debug builds with `-chatScrollProbe`: traces this row's height under its ID whenever it changes. Otherwise nothing.
    func rowHeightProbe(_ id: String) -> some View {
        #if DEBUG
        return background { RowHeightProbe(id: id) }
        #else
        return self
        #endif
    }

    /// Debug builds with `-chatScrollProbe`: traces the frame of the message list. Otherwise nothing.
    func chatScrollProbe() -> some View {
        #if DEBUG
        return background { ChatScrollProbe() }
        #else
        return self
        #endif
    }
}
