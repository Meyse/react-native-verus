// Stand-in for the parts of React that ios/VerusLightClient.swift uses.
import Foundation

public typealias RCTPromiseResolveBlock = (Any?) -> Void
public typealias RCTPromiseRejectBlock = (String?, String?, Error?) -> Void

open class RCTEventEmitter: NSObject {
  open class func requiresMainQueueSetup() -> Bool { false }
  @objc open func constantsToExport() -> [AnyHashable: Any]! { [:] }
  open func supportedEvents() -> [String] { [] }
  open func sendEvent(withName: String, body: Any) {}
}
