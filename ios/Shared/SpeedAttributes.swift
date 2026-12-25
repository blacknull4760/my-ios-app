import ActivityKit

@available(iOS 16.1, *)
struct SpeedAttributes: ActivityAttributes {
  struct ContentState: Codable, Hashable {
    var speed: Int
    var limit: Int
    var camera: Int
  }
}
