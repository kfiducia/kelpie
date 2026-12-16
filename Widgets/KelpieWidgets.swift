import SwiftUI
import WidgetKit

/// The widget extension: the at-a-glance widgets and the Live Activity.
@main
struct KelpieWidgets: WidgetBundle {
    var body: some Widget {
        GlanceWidget()
        HerdrLiveActivity()
    }
}
