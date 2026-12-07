//
//  ASAAttribution+purchaseEvents.swift
//  ASAAttribution
//
//  Created by Vladislav Dugnist on 15.12.2021.
//

import Foundation
import StoreKit

#if canImport(UIKit) && !os(watchOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

extension ASATools: SKPaymentTransactionObserver {

    func subscribeToPaymentQueue() {
        SKPaymentQueue.default().add(self)

        if #available(iOS 15, macOS 12, *) {
            self.storeKit2ListenerTask = Task.detached {
                for await verificationResult in Transaction.updates {
                    self.handleStoreKit2Result(verificationResult: verificationResult)
                }
            }

            // Transaction.updates does not replay a transaction the host app has already finished,
            // and purchases made through Product.purchase() in this process are never emitted to it.
            self.runStoreKit2BackfillIfNeeded()
        }

        self.subscribeToForegroundNotifications()
    }

    // MARK: - Public StoreKit 2 recording API

    /// Records a purchase made by the host app through `Product.purchase()`.
    ///
    /// StoreKit 2 does not deliver the result of `Product.purchase()` to `Transaction.updates`
    /// observers in the same process, so call this right after a successful purchase to report it
    /// immediately instead of waiting for the next launch / foreground scan.
    @available(iOS 15, macOS 12, *)
    public func recordPurchase(_ result: Product.PurchaseResult) {
        guard case let .success(verificationResult) = result else { return }
        self.handleStoreKit2Result(verificationResult: verificationResult)
    }

    /// Records a transaction the host app obtained from StoreKit 2.
    @available(iOS 15, macOS 12, *)
    public func recordTransaction(_ verificationResult: VerificationResult<Transaction>) {
        self.handleStoreKit2Result(verificationResult: verificationResult)
    }

    /// Records a transaction the host app has already verified.
    @available(iOS 15, macOS 12, *)
    public func recordTransaction(_ transaction: Transaction) {
        self.handleVerifiedStoreKit2Transaction(transaction)
    }

    // MARK: - Foreground re-scan

    private func subscribeToForegroundNotifications() {
        #if canImport(UIKit) && !os(watchOS)
        let notificationName = UIApplication.didBecomeActiveNotification
        #elseif os(macOS)
        let notificationName = NSApplication.didBecomeActiveNotification
        #else
        return
        #endif

        self.foregroundObserver = NotificationCenter.default.addObserver(forName: notificationName,
                                                                         object: nil,
                                                                         queue: nil) { [weak self] _ in
            self?.applicationDidBecomeActive()
        }
    }

    private func applicationDidBecomeActive() {
        if #available(iOS 15, macOS 12, *) {
            self.runStoreKit2BackfillIfNeeded()
        }

        // Coming back online / foreground is a good moment to retry pending uploads.
        self.queue.async {
            self.scheduleSyncPurchasedEvents()
        }
    }

    // MARK: - StoreKit 2 backfill

    /// Scans StoreKit 2 transaction history for auto-renewable purchases this library has not
    /// recorded yet. Throttled, and never runs concurrently with itself.
    @available(iOS 15, macOS 12, *)
    private func runStoreKit2BackfillIfNeeded() {
        self.queue.async {
            if self.storeKit2BackfillRunning {
                return
            }

            let now = Date()
            if let last = self.lastStoreKit2BackfillDate,
               now.timeIntervalSince(last) < self.storeKit2BackfillMinInterval {
                return
            }

            self.storeKit2BackfillRunning = true
            self.lastStoreKit2BackfillDate = now

            self.storeKit2BackfillTask = Task.detached {
                await self.backfillStoreKit2Transactions()
                self.finishStoreKit2Backfill()
            }
        }
    }

    private func finishStoreKit2Backfill() {
        self.queue.async {
            self.storeKit2BackfillRunning = false
        }
    }

    @available(iOS 15, macOS 12, *)
    private func backfillStoreKit2Transactions() async {
        for await verificationResult in Transaction.unfinished {
            self.handleStoreKit2Result(verificationResult: verificationResult)
        }

        // Only the original transaction of each subscription is reported; renewals share its
        // originalID and are matched server-side from App Store Server Notifications.
        // Purchases that predate the SDK are skipped in handleVerifiedStoreKit2Transaction.
        for await verificationResult in Transaction.all {
            guard case .verified(let transaction) = verificationResult else { continue }
            guard transaction.productType == .autoRenewable,
                  transaction.id == transaction.originalID else {
                continue
            }
            self.handleStoreKit2Result(verificationResult: verificationResult)
        }
    }

    // MARK: - StoreKit 2 transaction handling

    @available(iOS 15, macOS 12.0, *)
    private func handleStoreKit2Result(verificationResult: VerificationResult<Transaction>) {
        guard case let .verified(verifiedTransaction) = verificationResult else {
            return
        }
        self.handleVerifiedStoreKit2Transaction(verifiedTransaction)
    }

    @available(iOS 15, macOS 12.0, *)
    private func handleVerifiedStoreKit2Transaction(_ verifiedTransaction: Transaction) {
        if verifiedTransaction.ownershipType != .purchased {
            return
        }

        // Refunded or revoked: not a purchase to report.
        if verifiedTransaction.revocationDate != nil {
            return
        }

        if #available(iOS 16, macOS 13, *) {
            if verifiedTransaction.environment != .production {
                return
            }
        } else if self.isSandboxReceipt() {
            return
        }

        // Purchases made before this SDK was first launched predate attribution, including renewals
        // of such subscriptions (grace period for clock skew / late SDK initialization).
        let earliestPurchaseDate = Date(timeIntervalSince1970: self.installDate)
            .addingTimeInterval(-self.storeKit2BackfillInstallDateGrace)
        if verifiedTransaction.originalPurchaseDate < earliestPurchaseDate {
            return
        }

        let transactionId = String(verifiedTransaction.originalID)
        let isInitialTransaction = verifiedTransaction.id == verifiedTransaction.originalID
        let jsonString = String(data: verifiedTransaction.jsonRepresentation, encoding: .utf8)
        let countryCode = SKPaymentQueue.default().storefront?.countryCode

        self.queue.async {
            let stored = self.upsertPurchasedTransaction(transactionId: transactionId,
                                                         productIdentifier: verifiedTransaction.productID,
                                                         transactionDate: verifiedTransaction.originalPurchaseDate,
                                                         countryCode: countryCode,
                                                         storeKit2JSON: jsonString,
                                                         preferIncomingPayload: isInitialTransaction)
            if stored {
                self.scheduleSyncPurchasedEvents()
            }
        }
    }

    public func paymentQueue(_ queue: SKPaymentQueue,
                             updatedTransactions transactions: [SKPaymentTransaction]) {
        // SKPaymentTransaction is not thread-safe: StoreKit (or another observer finishing the
        // transaction) can mutate or release `original` after this callback returns. Read everything
        // here, on the callback's thread, and hand only plain values to `self.queue`.
        let snapshots: [StoreKit1TransactionSnapshot] = transactions.compactMap { transaction in
            guard transaction.transactionState == .purchased else { return nil }

            let original = transaction.original
            guard let ownTransactionId = transaction.transactionIdentifier, !ownTransactionId.isEmpty else {
                return nil
            }
            let originalTransactionId = original?.transactionIdentifier ?? ""
            let transactionId = originalTransactionId.isEmpty ? ownTransactionId : originalTransactionId

            let originalProductIdentifier = original?.payment.productIdentifier ?? ""
            let productIdentifier = originalProductIdentifier.isEmpty
                ? transaction.payment.productIdentifier
                : originalProductIdentifier

            return StoreKit1TransactionSnapshot(
                ownTransactionId: ownTransactionId,
                transactionId: transactionId,
                productIdentifier: productIdentifier,
                transactionDate: original?.transactionDate ?? transaction.transactionDate ?? Date(),
                isInitialTransaction: original == nil
                    || original?.transactionIdentifier == transaction.transactionIdentifier)
        }
        guard !snapshots.isEmpty else { return }

        let countryCode: String? = {
            if #available(iOS 13, macOS 10.15, *) {
                return queue.storefront?.countryCode
            } else {
                return nil
            }
        }()

        if #available(iOS 15, macOS 12, *) {
            // SKPaymentTransaction.original is only defined for restored transactions, so a renewal's
            // original transaction ID is unknown here. StoreKit 2 knows it: report through it.
            Task.detached {
                var unresolved: [StoreKit1TransactionSnapshot] = []
                for snapshot in snapshots {
                    if let result = await self.storeKit2Result(transactionId: snapshot.ownTransactionId,
                                                               productId: snapshot.productIdentifier) {
                        self.handleStoreKit2Result(verificationResult: result)
                    } else {
                        unresolved.append(snapshot)
                    }
                }
                self.recordStoreKit1Snapshots(unresolved, countryCode: countryCode)
            }
            return
        }

        self.recordStoreKit1Snapshots(snapshots, countryCode: countryCode)
    }

    /// Finds the StoreKit 2 transaction with the given ID, verified or not.
    @available(iOS 15, macOS 12, *)
    private func storeKit2Result(transactionId: String, productId: String) async -> VerificationResult<Transaction>? {
        guard let id = UInt64(transactionId) else { return nil }

        if let latest = await Transaction.latest(for: productId), latest.unsafePayloadValue.id == id {
            return latest
        }
        for await result in Transaction.unfinished where result.unsafePayloadValue.id == id {
            return result
        }
        for await result in Transaction.all where result.unsafePayloadValue.id == id {
            return result
        }
        return nil
    }

    /// Records StoreKit 1 transactions that StoreKit 2 could not resolve (or on systems without it).
    /// The transaction ID is the renewal's own ID when `original` is not set: the server matches it
    /// through the receipt.
    private func recordStoreKit1Snapshots(_ snapshots: [StoreKit1TransactionSnapshot], countryCode: String?) {
        guard !snapshots.isEmpty else { return }
        // Sandbox / TestFlight purchases are not reported, as on the StoreKit 2 path.
        if self.isSandboxReceipt() { return }

        self.queue.async {
            var storedAny = false
            for snapshot in snapshots {
                if self.upsertPurchasedTransaction(transactionId: snapshot.transactionId,
                                                   productIdentifier: snapshot.productIdentifier,
                                                   transactionDate: snapshot.transactionDate,
                                                   countryCode: countryCode,
                                                   storeKit2JSON: nil,
                                                   preferIncomingPayload: snapshot.isInitialTransaction) {
                    storedAny = true
                }
            }

            if storedAny {
                self.scheduleReceiptLoadIfNeeded()
                self.scheduleSyncPurchasedEvents()
            }
        }
    }

    /// The receipt of a sandbox or TestFlight build has this file name (iOS and its derivatives).
    private func isSandboxReceipt() -> Bool {
        return Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
    }

    @discardableResult
    private func upsertPurchasedTransaction(transactionId: String,
                                            productIdentifier: String,
                                            transactionDate: Date,
                                            countryCode: String?,
                                            storeKit2JSON: String?,
                                            preferIncomingPayload: Bool) -> Bool {
        if let index = self.purchasedEvents.firstIndex(where: { $0.transactionId == transactionId }) {
            let existing = self.purchasedEvents[index]
            if existing.synced {
                return false
            }

            var productId = existing.productId
            var purchaseDate = existing.purchaseDate
            var country = existing.countryCode
            var storedJSON = existing.storeKit2JSON

            if preferIncomingPayload {
                productId = productIdentifier
                purchaseDate = transactionDate
                if let storeKit2JSON = storeKit2JSON {
                    storedJSON = storeKit2JSON
                }
            } else if storedJSON == nil {
                storedJSON = storeKit2JSON
            }

            if let countryCode = countryCode, (country == nil || preferIncomingPayload) {
                country = countryCode
            }

            // A changed payload is a new request as far as the server is concerned,
            // so previous rejections no longer count against it.
            let updated = self.makePurchaseEvent(transactionId: transactionId,
                                                 productId: productId,
                                                 purchaseDate: purchaseDate,
                                                 countryCode: country,
                                                 receipt: existing.storeKit1Receipt,
                                                 storeKit2JSON: storedJSON,
                                                 synced: false,
                                                 rejectionCount: 0)
            guard self.purchaseContent(updated, differsFrom: existing) else { return false }

            self.purchasedEvents[index] = updated
            self.clearPurchaseRetry(transactionId)
            self.savePurchaseEvents()
            return true
        }

        self.purchasedEvents.append(self.makePurchaseEvent(transactionId: transactionId,
                                                           productId: productIdentifier,
                                                           purchaseDate: transactionDate,
                                                           countryCode: countryCode,
                                                           receipt: nil,
                                                           storeKit2JSON: storeKit2JSON,
                                                           synced: false,
                                                           rejectionCount: 0))
        self.clearPurchaseRetry(transactionId)
        self.savePurchaseEvents()
        return true
    }

    private func makePurchaseEvent(transactionId: String,
                                   productId: String,
                                   purchaseDate: Date,
                                   countryCode: String?,
                                   receipt: String?,
                                   storeKit2JSON: String?,
                                   synced: Bool,
                                   rejectionCount: Int) -> ASAToolsPurchaseEvent {
        return ASAToolsPurchaseEvent(purchaseDate: purchaseDate,
                                      transactionId: transactionId,
                                      productId: productId,
                                      storeKit1Receipt: receipt,
                                      storeKit2JSON: storeKit2JSON,
                                      countryCode: countryCode,
                                      synced: synced,
                                      rejectionCount: rejectionCount)
    }

    // SKReceiptRefreshRequest can prompt for the Apple ID, so retry the on-disk receipt instead.
    private func scheduleReceiptLoadIfNeeded() {
        guard !self.transactionIdsWaitingForReceipt().isEmpty else { return }
        guard !self.receiptLoadScheduled else { return }

        self.receiptLoadScheduled = true
        self.queue.asyncAfter(deadline: .now() + 2.0) {
            self.receiptLoadScheduled = false
            let waiting = self.transactionIdsWaitingForReceipt()
            guard !waiting.isEmpty else { return }

            _ = self.attachLatestReceiptToUnsyncedEvents()
            for transactionId in waiting {
                let attempts = self.receiptLoadAttempts[transactionId] ?? 0
                self.receiptLoadAttempts[transactionId] = attempts + 1
            }
            self.scheduleSyncPurchasedEvents(after: 0.2)
            self.scheduleReceiptLoadIfNeeded()
        }
    }

    private func transactionIdsWaitingForReceipt() -> [String] {
        return self.purchasedEvents.compactMap { event in
            guard !event.synced,
                  event.storeKit2JSON == nil,
                  event.rejectionCount < self.maxPurchaseRejections else { return nil }
            let attempts = self.receiptLoadAttempts[event.transactionId] ?? 0
            if attempts >= self.maxReceiptLoadAttempts {
                return nil
            }
            if attempts > 0 && event.storeKit1Receipt != nil {
                return nil
            }
            return event.transactionId
        }
    }

    private func attachLatestReceiptToUnsyncedEvents() -> Bool {
        guard let receipt = self.currentReceiptBase64() else { return false }

        var changed = false
        for index in self.purchasedEvents.indices {
            let existing = self.purchasedEvents[index]
            guard !existing.synced,
                  existing.storeKit2JSON == nil,
                  existing.rejectionCount < self.maxPurchaseRejections else { continue }
            guard existing.storeKit1Receipt != receipt else { continue }

            // The receipt file changes with every renewal, so a new receipt must not reset the
            // rejection count, or maxPurchaseRejections would never be reached.
            self.purchasedEvents[index] = self.makePurchaseEvent(transactionId: existing.transactionId,
                                                                 productId: existing.productId,
                                                                 purchaseDate: existing.purchaseDate,
                                                                 countryCode: existing.countryCode,
                                                                 receipt: receipt,
                                                                 storeKit2JSON: nil,
                                                                 synced: false,
                                                                 rejectionCount: existing.rejectionCount)
            self.clearPurchaseRetry(existing.transactionId)
            changed = true
        }

        if changed {
            self.savePurchaseEvents()
        }
        return changed
    }

    private func currentReceiptBase64() -> String? {
        guard let receiptURL = Bundle.main.appStoreReceiptURL,
              let receiptData = try? Data(contentsOf: receiptURL),
              !receiptData.isEmpty else {
            return nil
        }
        return receiptData.base64EncodedString()
    }

    func scheduleSyncPurchasedEvents(after delay: TimeInterval = 1.0) {
        self.purchaseSyncGeneration += 1
        let generation = self.purchaseSyncGeneration
        self.queue.asyncAfter(deadline: .now() + delay) {
            guard generation == self.purchaseSyncGeneration else { return }
            self.syncPurchasedEvents()
        }
    }

    func syncPurchasedEvents() {
        // While a user ID change is in flight, a purchase sent now would carry the old ID and could
        // reach the server after the merge. Every caller of syncNewUserIdIfNeeded resumes the
        // purchase sync from its completion.
        if self.isSyncingPurchases || self.isSyncingUserId {
            return
        }

        guard let apiToken = self.apiToken, !self.isApplicationTokenInvalid(apiToken) else {
            return
        }

        if self.syncNewUserIdIfNeeded(completion: { _ in
            self.syncPurchasedEvents()
        }) {
            return
        }

        self.scheduleReceiptLoadIfNeeded()

        guard let purchase = self.nextPurchaseToSync() else {
            self.scheduleBlockedPurchaseRetryIfNeeded()
            return
        }

        var parameters = purchase.dictionaryRepresentation()
        parameters["user_id"] = self.userIdForRequest()
        parameters["app_version"] = self.appVersion()
        parameters["os_version"] = self.osVersion()
        parameters["lib_version"] = ASATools.libVersion
        parameters["application_token"] = apiToken

        guard let body = try? JSONSerialization.data(withJSONObject: parameters, options: []) else {
            // Nothing the server can do about an unserializable payload; count it as a rejection.
            self.noteRejectedPurchase(purchase.transactionId, definitive: true)
            self.queue.async { self.syncPurchasedEvents() }
            return
        }

        self.isSyncingPurchases = true

        var request = URLRequest(url: URL(string: "https://asa.tools/api/purchase_event")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-type")
        request.httpBody = body
        URLSession.shared.dataTask(with: request) { data, response, error in
            self.queue.async {
                self.isSyncingPurchases = false

                switch self.purchaseUploadOutcome(data: data, response: response, error: error) {
                case .succeeded:
                    self.purchaseTransportAttempts = 0
                    self.purchaseTransportNotBefore = nil

                    if let index = self.purchasedEvents.firstIndex(where: { $0.transactionId == purchase.transactionId }),
                       !self.purchaseContent(self.purchasedEvents[index], differsFrom: purchase) {
                        // Synced events are kept only to de-duplicate, so the receipt / JSON are not needed.
                        self.purchasedEvents[index] = self.purchasedEvents[index].syncedWithoutPayload()
                        self.clearPurchaseRetry(purchase.transactionId)
                        self.savePurchaseEvents()
                    }
                    // If the content changed while this request was in flight the event stays
                    // unsynced and the new payload is sent on the next pass.

                case .transportFailure:
                    // No answer from the server at all: back off globally, nothing is wrong with this event.
                    self.noteTransportFailure()

                case .serverError:
                    // 5xx / 408 / 429 / unparseable body: the server is unhealthy for this request. Back off this
                    // event only (so others can proceed) but do not count it against the event.
                    self.noteRejectedPurchase(purchase.transactionId, definitive: false)

                case .rejected:
                    // The server answered with status != "ok" (or a permanent 4xx): a definitive decision about this payload.
                    self.noteRejectedPurchase(purchase.transactionId, definitive: true)

                case .applicationTokenInvalid:
                    // Says nothing about this event: keep it queued and stop sending requests for this token.
                    self.markApplicationTokenInvalid(apiToken)
                }

                self.syncPurchasedEvents()
            }
        }.resume()
    }

    private enum PurchaseUploadOutcome {
        case succeeded
        case transportFailure
        case serverError
        case rejected
        case applicationTokenInvalid
    }

    private func purchaseUploadOutcome(data: Data?, response: URLResponse?, error: Error?) -> PurchaseUploadOutcome {
        guard error == nil, let data = data else {
            return .transportFailure
        }

        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode >= 500 {
            return .serverError
        }

        guard let responseJSON = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: AnyObject],
              let status = responseJSON["status"] as? String else {
            // A 4xx without our JSON (e.g. 413 Payload Too Large) will not succeed on retry, so it counts
            // against the event. 408 / 429 are transient.
            if let statusCode = (response as? HTTPURLResponse)?.statusCode,
               (400..<500).contains(statusCode),
               statusCode != 408,
               statusCode != 429 {
                return .rejected
            }
            return .serverError
        }

        if status == ASATools.applicationTokenInvalidStatus {
            return .applicationTokenInvalid
        }

        return status == "ok" ? .succeeded : .rejected
    }

    private func nextPurchaseToSync(now: Date = Date()) -> ASAToolsPurchaseEvent? {
        if let transportNotBefore = self.purchaseTransportNotBefore, transportNotBefore > now {
            return nil
        }

        return self.purchasedEvents.first { event in
            guard !event.synced,
                  event.rejectionCount < self.maxPurchaseRejections,
                  self.isReadyToUpload(event) else {
                return false
            }
            let notBefore = self.purchaseRetryNotBefore[event.transactionId] ?? .distantPast
            return notBefore <= now
        }
    }

    private func isReadyToUpload(_ event: ASAToolsPurchaseEvent) -> Bool {
        if event.storeKit2JSON != nil {
            return true
        }

        let attempts = self.receiptLoadAttempts[event.transactionId] ?? 0
        if attempts == 0 {
            return false
        }
        if event.storeKit1Receipt != nil {
            return true
        }
        return attempts >= self.maxReceiptLoadAttempts
    }

    private func purchaseContent(_ event: ASAToolsPurchaseEvent, differsFrom snapshot: ASAToolsPurchaseEvent) -> Bool {
        return event.productId != snapshot.productId
            || event.purchaseDate != snapshot.purchaseDate
            || event.countryCode != snapshot.countryCode
            || event.storeKit1Receipt != snapshot.storeKit1Receipt
            || event.storeKit2JSON != snapshot.storeKit2JSON
    }

    /// - Parameter definitive: `true` when the server explicitly rejected the payload. Those rejections
    ///   are persisted with the event and, past `maxPurchaseRejections`, the event is no longer retried
    ///   (it is kept for de-duplication). Non-definitive failures only back off within this session.
    private func noteRejectedPurchase(_ transactionId: String, definitive: Bool) {
        let sessionAttempt = (self.purchaseRetrySessionAttempts[transactionId] ?? 0) + 1
        self.purchaseRetrySessionAttempts[transactionId] = sessionAttempt

        var attempt = sessionAttempt
        if definitive,
           let index = self.purchasedEvents.firstIndex(where: { $0.transactionId == transactionId }) {
            self.purchasedEvents[index].rejectionCount += 1
            self.savePurchaseEvents()
            attempt = max(attempt, self.purchasedEvents[index].rejectionCount)
        }

        let delay = min(pow(2.0, Double(attempt)), 300.0)
        self.purchaseRetryNotBefore[transactionId] = Date().addingTimeInterval(delay)
    }

    private func noteTransportFailure() {
        self.purchaseTransportAttempts += 1
        let delay = min(pow(2.0, Double(self.purchaseTransportAttempts)), 300.0)
        self.purchaseTransportNotBefore = Date().addingTimeInterval(delay)
    }

    private func clearPurchaseRetry(_ transactionId: String) {
        self.purchaseRetrySessionAttempts[transactionId] = nil
        self.purchaseRetryNotBefore[transactionId] = nil
    }

    private func scheduleBlockedPurchaseRetryIfNeeded() {
        if self.purchaseRetryTimerArmed { return }

        let now = Date()
        var dates = self.purchaseRetryNotBefore.values.filter { $0 > now }
        if let transportNotBefore = self.purchaseTransportNotBefore, transportNotBefore > now {
            dates.append(transportNotBefore)
        }
        if let userIdSyncNotBefore = self.userIdSyncNotBefore, userIdSyncNotBefore > now {
            dates.append(userIdSyncNotBefore)
        }
        guard let soonest = dates.min() else { return }

        self.purchaseRetryTimerArmed = true
        let delay = max(soonest.timeIntervalSinceNow, 0.1)
        self.queue.asyncAfter(deadline: .now() + delay) {
            self.purchaseRetryTimerArmed = false
            self.syncPurchasedEvents()
        }
    }
    
    internal func getPurchaseEvents() -> [ASAToolsPurchaseEvent]? {
        guard let eventsData = UserDefaults.standard.data(forKey: ASATools.purchaseEvents) else {
            return nil
        }
        
        guard let events = try? JSONDecoder().decode([ASAToolsPurchaseEvent].self, from: eventsData) else {
            return nil
        }
        
        return events
    }

    private func savePurchaseEvents() {
        guard let data = try? JSONEncoder().encode(self.purchasedEvents.map { $0.withoutReceipt() }) else {
            return
        }
        
        UserDefaults.standard.set(data, forKey: ASATools.purchaseEvents)
    }
}

/// Plain values read from an `SKPaymentTransaction` on StoreKit's callback thread.
private struct StoreKit1TransactionSnapshot {
    /// The transaction's own ID (a renewal's ID differs from its subscription's original ID).
    let ownTransactionId: String
    /// The original transaction ID when StoreKit 1 provides it, otherwise `ownTransactionId`.
    let transactionId: String
    let productIdentifier: String
    let transactionDate: Date
    let isInitialTransaction: Bool
}
