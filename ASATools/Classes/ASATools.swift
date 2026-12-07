//
//  ASAAttribution.swift
//  ASAAttribution
//
//  Created by Vladislav Dugnist on 16.11.2021.
//

import AdServices

#if canImport(UIKit)
import UIKit
#endif

public class ASATools: NSObject {
    @objc public static let instance = ASATools()
    internal static let libVersion = "1.6.0"
    
    private static let attributionCompletedDefaultsKey = "asa_attribution_completed"
    private static let installDateDefaultsKey = "asa_attribution_install_date"
    internal static let userIdDefaultsKey = "asa_attribution_user_id"
    internal static let newUserIdDefaultsKey = "asa_attribution_new_user_id"
    internal static let userIdKnownToServerDefaultsKey = "asa_attribution_user_id_known_to_server"
    internal static let userIdSyncRejectedIdDefaultsKey = "asa_attribution_user_id_sync_rejected_id"
    internal static let userIdSyncRejectionsDefaultsKey = "asa_attribution_user_id_sync_rejections"
    internal static let purchaseEvents = "asa_attribution_purchase_events"
    internal static let retentionRate = "asa_attribution_retention_rate"
    private static let invalidApplicationTokenDefaultsKey = "asa_attribution_invalid_application_token"
    internal static let applicationTokenInvalidStatus = "application_token_invalid"

    // 3 attempts with 5 seconds delay as in documentation for AAAttribution.attributionToken()
    private var appleAttributionRequestsAttempts: Int = 3
    private let appleAttributionRequestDelay: TimeInterval = 5.0
    private var attributionTokenGenerationRequestsAttempts: Int = 3
    private let attributionTokenGenerationRequestsDelay: TimeInterval = 3.0
    internal var libInitialized = false

    internal let queue = DispatchQueue(label: "asatools", qos: .utility)
    /// Guards the user ID keys in UserDefaults: the public `userID` is used from any thread.
    /// Recursive: `UserDefaults.didChangeNotification` is posted synchronously on the writing thread,
    /// so an observer that reads `userID` re-enters the lock while it is held.
    internal let userIdLock = NSRecursiveLock()
    internal var isSyncingPurchases: Bool = false
    internal var isSyncingUserId: Bool = false
    /// True while the attribution request is in flight: it registers the user ID with the server.
    internal var isAttributing: Bool = false
    internal var userIdSyncAttempts = 0
    internal var userIdSyncNotBefore: Date?
    internal var apiToken: String? = nil
    internal var storeKit2ListenerTask: Any? = nil
    internal var storeKit2BackfillTask: Any? = nil
    internal var storeKit2BackfillRunning = false
    internal var lastStoreKit2BackfillDate: Date?
    internal let storeKit2BackfillMinInterval: TimeInterval = 60.0
    internal let storeKit2BackfillInstallDateGrace: TimeInterval = 24 * 60 * 60
    internal var foregroundObserver: Any? = nil
    internal var purchaseSyncGeneration = 0
    internal var purchaseRetrySessionAttempts: [String: Int] = [:]
    internal var purchaseRetryNotBefore: [String: Date] = [:]
    internal var purchaseRetryTimerArmed = false
    internal var purchaseTransportAttempts = 0
    internal var purchaseTransportNotBefore: Date?
    internal var receiptLoadAttempts: [String: Int] = [:]
    internal var receiptLoadScheduled = false
    internal let maxReceiptLoadAttempts = 5
    internal let maxPurchaseRejections = 10
    internal lazy var purchasedEvents: [ASAToolsPurchaseEvent] = {
        let stored = getPurchaseEvents() ?? []
        // Earlier versions persisted the full receipt in every event; drop it once.
        let compacted = stored.map { $0.synced ? $0.syncedWithoutPayload() : $0.withoutReceipt() }
        if compacted != stored, let data = try? JSONEncoder().encode(compacted) {
            UserDefaults.standard.set(data, forKey: ASATools.purchaseEvents)
        }
        return compacted
    }()
    
    // Private: every instance would add its own StoreKit observers and overwrite the others' stored events.
    private override init() {
        super.init()

        let purchasesMigratedKey = "asaattribution_purchases_migrated_1.4.0"
        if UserDefaults.standard.bool(forKey: purchasesMigratedKey) == false {
            UserDefaults.standard.removeObject(forKey: ASATools.purchaseEvents)
            UserDefaults.standard.set(true, forKey: purchasesMigratedKey)
        }

        // Upgrades from versions that did not track this: if a user ID already exists, an earlier
        // version may have sent it, so assume the server knows it.
        if UserDefaults.standard.object(forKey: ASATools.userIdKnownToServerDefaultsKey) == nil {
            let userIdExists = UserDefaults.standard.string(forKey: ASATools.userIdDefaultsKey) != nil
            UserDefaults.standard.set(userIdExists, forKey: ASATools.userIdKnownToServerDefaultsKey)
        }

        self.subscribeToPaymentQueue()
    }

    /// The user ID as the host app last set it. While a change is still being synced to the server,
    /// this returns the new value; requests keep using the ID the server knows until the sync succeeds.
    @objc public var userID: String {
        get {
            self.userIdLock.lock()
            defer { self.userIdLock.unlock() }
            return UserDefaults.standard.string(forKey: ASATools.newUserIdDefaultsKey) ?? self.lockedStoredUserID()
        }
        set {
            self.userIdLock.lock()
            let defaults = UserDefaults.standard
            let effectiveUserId = defaults.string(forKey: ASATools.newUserIdDefaultsKey) ?? self.lockedStoredUserID()
            if newValue == effectiveUserId {
                self.userIdLock.unlock()
                return
            }

            if !defaults.bool(forKey: ASATools.userIdKnownToServerDefaultsKey) {
                // No request has carried the current ID yet, so it can be replaced without telling the server.
                defaults.set(newValue, forKey: ASATools.userIdDefaultsKey)
                defaults.removeObject(forKey: ASATools.newUserIdDefaultsKey)
                self.userIdLock.unlock()
                return
            }

            // Kept even when it equals the stored ID: a sync to another ID may be in flight and
            // this value has to win once it finishes. syncNewUserIdIfNeeded drops it if it is a no-op.
            defaults.set(newValue, forKey: ASATools.newUserIdDefaultsKey)
            self.userIdLock.unlock()

            self.queue.async {
                _ = self.syncNewUserIdIfNeeded(completion: { _ in
                    self.scheduleSyncPurchasedEvents()
                })
            }
        }
    }

    /// The user ID the server knows about. Must be called with `userIdLock` held.
    internal func lockedStoredUserID() -> String {
        if let result = UserDefaults.standard.string(forKey: ASATools.userIdDefaultsKey) {
            return result
        }

        let result = UUID().uuidString
        UserDefaults.standard.set(result, forKey: ASATools.userIdDefaultsKey)
        return result
    }

    internal var storedUserID: String {
        self.userIdLock.lock()
        defer { self.userIdLock.unlock() }
        return self.lockedStoredUserID()
    }

    /// The user ID to put in a request to the server. From this point on the ID is considered known to
    /// the server, so later changes go through update_user_id instead of silently replacing it.
    internal func userIdForRequest() -> String {
        self.userIdLock.lock()
        defer { self.userIdLock.unlock() }
        UserDefaults.standard.set(true, forKey: ASATools.userIdKnownToServerDefaultsKey)
        return self.lockedStoredUserID()
    }

    @objc private var firstInstallOnDevice: Bool {
        set {
            KeychainWrapper.storeBool(newValue, forKey: "first_install_on_device")
        }
        get {
            return KeychainWrapper.boolValueFor(key: "first_install_on_device") ?? true
        }
    }

    @objc private var firstInstallOnAccount: Bool {
        set {
            KeychainWrapper.storeBool(newValue, forKey: "first_install_on_account", syncInKeychain: true)
        }
        get {
            return KeychainWrapper.boolValueFor(key: "first_install_on_account", syncInKeycnain: true) ?? true
        }
    }

    @objc private var initialUserID: String? {
        set {
            guard let newValue = newValue else { return }
            KeychainWrapper.storeString(newValue, forKey: "initial_user_id")
        }
        get {
            return KeychainWrapper.stringValueFor(key: "initial_user_id")
        }
    }

    var installDate: TimeInterval = {
        if let date = UserDefaults.standard.object(forKey: ASATools.installDateDefaultsKey) as? Date  {
            return date.timeIntervalSince1970
        }
        
        let date = Date()
        UserDefaults.standard.set(date, forKey: ASATools.installDateDefaultsKey)
        return date.timeIntervalSince1970
    }()
        
    internal var attributionCompleted: Bool {
        get {
            return UserDefaults.standard.bool(forKey: ASATools.attributionCompletedDefaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: ASATools.attributionCompletedDefaultsKey)
        }
    }

    /// Starts the library: attributes the install (once per install) and uploads purchases.
    ///
    /// - Parameter completion: called on the main queue with the attribution result. It is called
    ///   only by the call that actually performs attribution: not on later launches once attribution
    ///   has completed (store the result yourself if you need it again), and not for repeated calls
    ///   within the same launch, whose token is ignored.
    @objc public func attribute(apiToken: String,
                          completion: ((_ response: AttributionResponse?, _ error: Error?) -> ())? = nil) {
        if apiToken.count != 36 {
            #if DEBUG
            fatalError("Please provide API key from ASATools dashboard settings")
            #else
            return
            #endif
        }

        self.queue.async {
            if self.libInitialized {
                self.scheduleSyncPurchasedEvents()
                return
            }

            self.libInitialized = true
            self.apiToken = apiToken

            if self.isApplicationTokenInvalid(apiToken) {
                DispatchQueue.main.async {
                    completion?(nil, ASAToolsErrorCodes.errorResponseFromASATools.error(message: "ASATools error response: application token is invalid"))
                }
                return
            }

            if self.attributionCompleted {
                #if DEBUG
                print("ASATools: attribution already completed")
                #endif
                // A pending user ID change goes first; its completion resumes the purchase sync.
                if !self.syncNewUserIdIfNeeded(completion: { _ in self.scheduleSyncPurchasedEvents() }) {
                    self.scheduleSyncPurchasedEvents()
                }
                return
            }

            // Purchases observed before attribution finishes still need to upload.
            self.scheduleSyncPurchasedEvents()

            if #available(iOS 14.3, macOS 11.1, *) {
                self.isAttributing = true
                self.attributeWith(apiToken: apiToken) { response, error in
                    self.isAttributing = false
                    if response != nil {
                        // The server now knows this user, so earlier update_user_id rejections are stale.
                        self.resetUserIdSyncRejections()
                    }
                    self.scheduleSyncPurchasedEvents()
                    
                    DispatchQueue.main.async {
                        #if DEBUG
                        print("ASATools: attribution " + ((error == nil) ? "successful" : "error: \(String(describing: error?.localizedDescription)))"))
                        #endif
                        completion?(response, error)
                    }
                }
            } else {
                self.attributionCompleted = true
                DispatchQueue.main.async {
                    #if DEBUG
                    print("ASATools: attribution available only for iOS 14.3+ and macOS 11.1+")
                    #endif
                    completion?(nil, ASAToolsErrorCodes.unsupportedIOSVersion.error())
                }
            }
        }
    }

    // Stored per token, so an app update that ships a corrected token starts working again.
    internal func isApplicationTokenInvalid(_ token: String) -> Bool {
        return UserDefaults.standard.string(forKey: ASATools.invalidApplicationTokenDefaultsKey) == token
    }

    internal func markApplicationTokenInvalid(_ token: String) {
        UserDefaults.standard.set(token, forKey: ASATools.invalidApplicationTokenDefaultsKey)
    }

    @available(iOS 14.3, macOS 11.1, *)
    private func attributeWith(apiToken: String,
                               completion: @escaping (_ response: AttributionResponse?, _ error: Error?) -> ()) {
        let attributionToken: String
        let installDate = self.installDate

        do {
            try attributionToken = AAAttribution.attributionToken()
        } catch {
            if self.attributionTokenGenerationRequestsAttempts > 0 {
                self.attributionTokenGenerationRequestsAttempts -= 1
                self.queue.asyncAfter(deadline: DispatchTime.now() + self.attributionTokenGenerationRequestsDelay) {
                    self.attributeWith(apiToken: apiToken, completion: completion)
                }
            } else {
                completion(nil, ASAToolsErrorCodes.errorGeneratingAttributionToken.error())
            }
            return
        }

        self.attributeASAToken(attributionToken) { response, error in
            self.attributeASATokenResponse(attributionToken: attributionToken,
                                           apiToken: apiToken,
                                           installDate: installDate,
                                           asaResponse: response,
                                           completion: completion)
        }
    }

    private func attributeASAToken(_ token: String,
                        completion: @escaping (_ response: [String: AnyHashable]?, _ error: Error?) -> ()) {
        var request = URLRequest(url: URL(string:"https://api-adservices.apple.com/api/v1/")!)
        request.httpMethod = "POST"
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(token.utf8)
        URLSession.shared.dataTask(with: request) { data, response, error in
            self.queue.async {
                let statusCode = (response as? HTTPURLResponse)?.statusCode
                // 400 means the token is invalid: the same token will never succeed. Transport errors,
                // 404 (attribution not available yet) and 5xx are worth retrying.
                let retryable = error != nil || statusCode == nil || (statusCode != 200 && statusCode != 400)
                if retryable && self.appleAttributionRequestsAttempts > 0 {
                    self.appleAttributionRequestsAttempts -= 1
                    self.queue.asyncAfter(deadline: DispatchTime.now() + self.appleAttributionRequestDelay) {
                        self.attributeASAToken(token, completion: completion)
                    }
                    return
                }

                if let error = error {
                    completion(nil, ASAToolsErrorCodes.errorResponseFromAppleAttribution.error(message: "error response: \(error.localizedDescription)"))
                    return
                }

                guard let httpResponse = response as? HTTPURLResponse else {
                    completion(nil, ASAToolsErrorCodes.errorResponseFromAppleAttribution.error(message: "response type: \(String(describing: type(of: response))) data: \(String(data: data ?? Data(), encoding: .utf8) ?? "none")"))
                    return
                }

                // An error body is not an attribution record.
                guard httpResponse.statusCode == 200 else {
                    completion(nil, ASAToolsErrorCodes.errorResponseFromAppleAttribution.error(message: "status code: \(httpResponse.statusCode)"))
                    return
                }

                guard let data = data,
                      let result = try? JSONSerialization.jsonObject(with: data, options: [])
                        as? [String: AnyHashable] else {
                            completion(nil, ASAToolsErrorCodes.errorResponseFromAppleAttribution.error(message: "status code: \(httpResponse.statusCode)"))
                          return
                      }

                completion(result, nil)
            }
        }.resume()
    }
    
    private func attributeASATokenResponse(attributionToken: String,
                                           apiToken: String,
                                           installDate: TimeInterval,
                                           asaResponse: [String: AnyHashable]?,
                                           completion: @escaping (_ response: AttributionResponse?,
                                                                  _ error: Error?) -> ()) {
        var request = URLRequest(url: URL(string:"https://asa.tools/api/attribution")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let userId = self.userIdForRequest()
        var bodyJSON: [String: AnyHashable] = ["application_token": apiToken,
                                               "attribution_token": attributionToken,
                                               "user_id": userId,
                                               "lib_version": ASATools.libVersion,
                                               "os_version": self.osVersion(),
                                               "first_install_on_device": self.firstInstallOnDevice,
                                               "first_install_on_account": self.firstInstallOnAccount,
                                               "install_date": installDate]
        bodyJSON["app_version"] = self.appVersion()
        bodyJSON["asa_attribution_response"] = asaResponse
        bodyJSON["initial_user_id"] = self.initialUserID
        request.httpBody = try? JSONSerialization.data(withJSONObject: bodyJSON, options: [])
        
        URLSession.shared.dataTask(with: request) { optionalData, response, error in
            self.queue.async {
                guard error == nil,
                      let data = optionalData,
                      let responseJSON = (try? JSONSerialization.jsonObject(with: data, options: []))
                        as? [String: AnyHashable] else {
                          completion(nil, ASAToolsErrorCodes.errorResponseFromASATools.error(message: "response is empty or not a json: \(String(data: optionalData ?? Data(), encoding: .utf8) ?? "none") statusCode: \((response as? HTTPURLResponse)?.statusCode ?? 0)"))
                          return
                      }

                guard let responseStatus = responseJSON["status"] as? String,
                        responseStatus == "ok" else {
                    if (responseJSON["status"] as? String) == ASATools.applicationTokenInvalidStatus {
                        self.markApplicationTokenInvalid(apiToken)
                    }

                    if (responseJSON["status"] as? String) == "apple_attribution_error" {
                        completion(nil, ASAToolsErrorCodes.errorResponseFromAppleAttribution.error(message: (responseJSON["error_message"] as? String ?? "")))
                    } else {
                        completion(nil, ASAToolsErrorCodes.errorResponseFromASATools.error(message: "ASATools error response: " + (responseJSON["error_message"] as? String ?? "")))
                    }
                    return
                }
                
                guard let status = responseJSON["attribution_status"] as? String else {
                    completion(nil, ASAToolsErrorCodes.errorResponseFromASATools.error(message: "attribution status is empty"))
                    return
                }

                switch status {
                case "attributed": break
                case "organic":
                    self.attributionCompleted = true
                    self.firstInstallOnDevice = false
                    self.firstInstallOnAccount = false
                    if self.initialUserID == nil {
                        self.initialUserID = userId
                    }
                    completion(AttributionResponse(status: .organic, result: nil), nil)
                    return
                case "error":
                    completion(nil, ASAToolsErrorCodes.errorResponseFromASATools.error(message: "attribution_status code is error"))
                    return
                default:
                    completion(nil, ASAToolsErrorCodes.errorResponseFromASATools.error(message: "attribution_status key unsupported: " + status))
                    return
                }
                
                guard let organizationId = responseJSON["organization_id"] as? Int,
                      let campaignId = responseJSON["campaign_id"] as? Int,
                      let adGroupId = responseJSON["ad_group_id"] as? Int,
                      let conversionTypeString = responseJSON["conversion_type"] as? String,
                      let conversionType = AttributionResult.ConversionType.from(string: conversionTypeString),
                      let region = responseJSON["region"] as? String,
                      let campaignName = responseJSON["campaign_name"] as? String,
                      let adGroupName = responseJSON["ad_group_name"] as? String,
                      let claimTypeString = responseJSON["claim_type"] as? String,
                      let claimType = AttributionResult.ClaimType.from(string: claimTypeString)
                else {
                    completion(nil, ASAToolsErrorCodes.errorResponseFromASATools.error(message: "one of required fields is missing: " + (String(data: data, encoding: .utf8) ?? "")))
                          return
                      }
                        
                let keywordId: Int? = responseJSON["keyword_id"] as? Int
                let creativeSetId: Int? = responseJSON["creative_set_id"] as? Int
                let keywordName: String? = responseJSON["keyword_name"] as? String
                let supplyPlacement: String? = responseJSON["supply_placement"] as? String
                
                let attributionResult = AttributionResult(
                    organizationId: organizationId,
                    campaignId: campaignId,
                    adGroupId: adGroupId,
                    keywordId: keywordId,
                    creativeSetId: creativeSetId,
                    conversionType: conversionType,
                    claimType: claimType,
                    supplyPlacement: supplyPlacement,
                    region: region,
                    campaignName: campaignName,
                    adGroupName: adGroupName,
                    keywordName: keywordName)

                self.attributionCompleted = true
                self.firstInstallOnDevice = false
                self.firstInstallOnAccount = false
                if self.initialUserID == nil {
                    self.initialUserID = userId
                }
                completion(AttributionResponse(status: .attributed, result: attributionResult), nil)
            }
        }.resume()
    }
    
    internal func osVersion() -> String {
        #if canImport(UIKit)
        let systemName = UIDevice.current.systemName
        #elseif os(macOS)
        let systemName = "macOS"
        #else
        #error("Unsupported platform")
        #endif

        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(systemName)_\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }
    
    internal func appVersion() -> String? {
        return (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
    }
}
