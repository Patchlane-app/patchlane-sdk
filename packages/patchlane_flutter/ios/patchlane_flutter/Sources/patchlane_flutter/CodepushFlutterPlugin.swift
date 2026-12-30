import DeviceCheck
import Flutter
import Foundation
import Security

/// Has Apple vouch for a report of an installed patch: App Attest says that
/// it comes from a real iPhone with the real app on it.
public class CodepushFlutterPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "dev.patchlane/patchlane_flutter", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(CodepushFlutterPlugin(), channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "proof" else {
      result(FlutterMethodNotImplemented)
      return
    }
    let arguments = call.arguments as? [String: Any]
    guard let challenge = arguments?["challenge"] as? FlutterStandardTypedData else {
      result(nil)
      return
    }
    prove(challenge.data) { answer in
      DispatchQueue.main.async { result(answer) }
    }
  }

  /// Answers with what Apple says about a new key made for challenge (32
  /// bytes), or nil: on a simulator, without a network, or for an app
  /// without an App ID. The key is of no other use and never used again.
  private func prove(_ challenge: Data, _ done: @escaping ([String: Any]?) -> Void) {
    let service = DCAppAttestService.shared
    guard service.isSupported else {
      done(nil)
      return
    }
    DispatchQueue.global(qos: .utility).async {
      guard let team = Self.team() else {
        done(nil)
        return
      }
      service.generateKey { key, _ in
        guard let key = key else {
          done(nil)
          return
        }
        service.attestKey(key, clientDataHash: challenge) { object, _ in
          guard let object = object else {
            done(nil)
            return
          }
          done(["attestation": FlutterStandardTypedData(bytes: object), "team": team])
        }
      }
    }
  }

  /// The team the app is signed by. No call tells it, but the keychain says
  /// to which group an item belongs, and that begins with the team.
  private static func team() -> String? {
    let item: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "dev.patchlane.team",
      kSecAttrAccount as String: "team",
    ]
    var add = item
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    add[kSecReturnAttributes as String] = true
    SecItemDelete(item as CFDictionary)
    var found: CFTypeRef?
    let status = SecItemAdd(add as CFDictionary, &found)
    SecItemDelete(item as CFDictionary)
    guard status == errSecSuccess, let attributes = found as? [String: Any],
      let group = attributes[kSecAttrAccessGroup as String] as? String,
      let team = group.split(separator: ".").first
    else {
      return nil
    }
    return String(team)
  }
}
