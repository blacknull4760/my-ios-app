import ActivityKit
import SwiftUI
import WidgetKit

struct SpeedView: View {
  let state: SpeedAttributes.ContentState

  var body: some View {
    let over = state.limit > 0 && state.speed > state.limit
    HStack(spacing: 10) {
      Text(state.limit > 0 ? "\(state.limit)" : "--")
        .font(.title2.bold())
        .foregroundColor(.black)
        .frame(width: 48, height: 48)
        .background(Circle().fill(Color.white))
        .overlay(Circle().stroke(Color.red, lineWidth: 5))
      VStack(alignment: .leading) {
        Text("\(state.speed) km/h")
          .font(.title2.bold())
          .foregroundColor(over ? .red : .primary)
        if state.camera >= 0 {
          Text("Camera \(state.camera) m").font(.caption)
        }
      }
    }
    .padding(8)
  }
}

@main
struct SpeedWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: SpeedAttributes.self) { context in
      SpeedView(state: context.state)
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.bottom) { SpeedView(state: context.state) }
      } compactLeading: {
        Text("\(context.state.speed)")
      } compactTrailing: {
        Text(context.state.limit > 0 ? "/\(context.state.limit)" : "/--")
      } minimal: {
        Text("\(context.state.speed)")
      }
    }
    .supplementalActivityFamilies([.small])
  }
}
