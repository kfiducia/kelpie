import ActivityKit
import HerdrKit

/// The Herdr Live Activity (compiled into the app, which starts and updates it, and the widget
/// extension, which draws it). The name is part of the contract with the Mac's sender: ActivityKit
/// matches pushes to it by type name.
struct HerdrActivityAttributes: ActivityAttributes {
    /// `{"needsYou", "working", "done", "top", "updatedMs"}`: see GlanceState.
    typealias ContentState = GlanceState
    var name: String = "Kelpie"
}
