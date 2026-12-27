// Screenshot harness (debug builds only): launch arguments open the app straight on a screen, a
// scroll position and a state, so tools/shots.sh can photograph every screen in the simulator
// without tapping. Release builds ignore all of it.
//   -shot today|trends|ring|advanced|about|calibration|layout|measure|widgets|moveout|movein
//   -shotScroll <panel id>      -shotState empty|error|syncing|searching|stopped      -shotFocus <trend title>
// Any @AppStorage value can be set the same way (-readinessExpanded YES, -trendDays 30).
import OuraKit
import SwiftUI

enum Shot {
    private static func value(_ flag: String) -> String? {
        #if DEBUG
        let a = ProcessInfo.processInfo.arguments
        if let i = a.firstIndex(of: flag), i + 1 < a.count { return a[i + 1] }
        #endif
        return nil
    }

    static let screen = value("-shot")
    static let scroll = value("-shotScroll")
    static let state = value("-shotState")
    /// -shotPresent measure|keyboard: open the measure sheet on Today, or the keyboard on Ring's weight.
    static let present = value("-shotPresent")
    static let focus = value("-shotFocus")
    /// Screens that normally sit behind a tap, shown on their own.
    static var isDeep: Bool { ["advanced", "about", "calibration", "layout", "measure", "widgets", "moveout", "movein", "sources"].contains(screen ?? "") }
}

extension View {
    /// Scroll to the panel named by -shotScroll once the screen has laid out.
    func shotScroll(_ proxy: ScrollViewProxy) -> some View {
        onAppear {
            guard let id = Shot.scroll else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { proxy.scrollTo(id, anchor: .top) }
        }
    }
}

#if DEBUG
struct ShotScreen: View {
    var body: some View {
        switch Shot.screen {
        case "sources": NavigationStack { SharedActivityView() }
        case "advanced": NavigationStack { AdvancedView() }
        case "about": NavigationStack { AboutView() }
        case "calibration": NavigationStack { CalibrationView() }
        case "layout": NavigationStack { TodayLayoutView() }
        case "measure": MeasureSheet(kind: .heartRate)
        case "moveout": MoveOutSheet()
        case "movein": MoveInSheet()
        default: WidgetGallery()
        }
    }
}

/// Every widget at its real size, drawn from the same snapshot the widgets read. Not a Lock
/// Screen: the system's tinting and vibrancy are only approximated by a plain white-on-photo look.
struct WidgetGallery: View {
    @EnvironmentObject var model: RingModel

    var body: some View {
        let entry = Entry(date: Date(), snapshot: WidgetSnapshot(generated: Date(), lastSync: model.lastSync, stepGoal: model.stepGoal,
                                                                today: model.today, visibility: model.visibility))
        ScrollView {
            VStack(spacing: 20) {
                Text("Home Screen").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 16) {
                    home { SmallView(entry: entry) }
                    home { ActivitySmallView(entry: entry) }
                }
                home(width: 344) { MediumView(entry: entry) }
                Text("Lock Screen").font(.caption).foregroundStyle(.secondary)
                VStack(spacing: 14) {
                    lock { InlineView(entry: entry) }.frame(height: 22)
                    HStack(spacing: 14) {
                        lock { RectangularView(entry: entry) }.frame(width: 160, height: 72)
                        lock { CircularView(entry: entry) }.frame(width: 72, height: 72)
                    }
                    HStack(spacing: 14) {
                        lock { ActivityRectangularView(entry: entry) }.frame(width: 160, height: 72)
                        lock { ActivityCircularView(entry: entry) }.frame(width: 72, height: 72)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity)
                .background(LinearGradient(colors: [Color(red: 0.16, green: 0.2, blue: 0.33), Color(red: 0.45, green: 0.3, blue: 0.32)],
                                           startPoint: .top, endPoint: .bottom), in: RoundedRectangle(cornerRadius: 28))
                .environment(\.colorScheme, .dark)
            }
            .padding(16)
        }
        .background(Color(white: 0.5).opacity(0.25))
    }

    private func home(width: CGFloat = 164, @ViewBuilder _ content: () -> some View) -> some View {
        content()
            .padding(16)
            .frame(width: width, height: 164)
            .background(Theme.background, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private func lock(@ViewBuilder _ content: () -> some View) -> some View {
        content().foregroundStyle(.white).tint(.white)
    }
}
#endif
