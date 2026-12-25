import ActivityKit
import Flutter
import GoogleMaps
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    if let key = Bundle.main.object(forInfoDictionaryKey: "GMSApiKey") as? String {
      GMSServices.provideAPIKey(key)
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let channel = FlutterMethodChannel(
      name: "speed_activity",
      binaryMessenger: engineBridge.applicationRegistrar.messenger())
    channel.setMethodCallHandler { call, result in
      if #available(iOS 16.2, *) {
        let data = call.arguments as? [String: Int]
        Task { @MainActor in
          let running = Activity<SpeedAttributes>.activities
          if call.method == "end" {
            for activity in running {
              await activity.end(nil, dismissalPolicy: .immediate)
            }
          } else if let d = data {
            let content = ActivityContent(
              state: SpeedAttributes.ContentState(
                speed: d["speed"] ?? 0, limit: d["limit"] ?? -1, camera: d["camera"] ?? -1),
              staleDate: Date().addingTimeInterval(60))
            if let activity = running.first(where: { $0.activityState != .ended && $0.activityState != .dismissed }) {
              await activity.update(content)
            } else {
              _ = try? Activity.request(attributes: SpeedAttributes(), content: content)
            }
          }
          result(nil)
        }
      } else {
        result(nil)
      }
    }
  }
}
