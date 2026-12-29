import Flutter
import Foundation

@MainActor
final class TopShelfChannel: NSObject {
    private let channel: FlutterMethodChannel
    private var pendingDeepLink: String?

    private let store = TopShelfStore()

    init(messenger: FlutterBinaryMessenger) {
        channel = FlutterMethodChannel(
            name: "moonfin/appletv_topshelf", binaryMessenger: messenger)
        super.init()
        channel.setMethodCallHandler { [weak self] call, result in
            self?.handle(call, result: result)
        }
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "writeCache":
            let args = call.arguments as? [String: Any] ?? [:]
            let sections = args["sections"] as? [[String: Any]] ?? []
            store.write(sections: sections)
            result(nil)
        case "clearCache":
            store.clear()
            result(nil)
        case "getInitialDeepLink":
            let link = pendingDeepLink
            pendingDeepLink = nil
            result(link)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    func deliverDeepLink(_ url: URL, isLaunch: Bool) {
        let value = url.absoluteString
        if isLaunch {
            pendingDeepLink = value
        } else {
            channel.invokeMethod("onDeepLink", arguments: value)
        }
    }
}
