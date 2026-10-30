//
//  ASAAttributionPurchaseEvent.swift
//  ASAAttribution
//
//  Created by Vladislav Dugnist on 15.12.2021.
//

import Foundation

struct ASAToolsPurchaseEvent: Equatable, Codable {
    let purchaseDate: Date
    let transactionId: String
    let productId: String
    let storeKit1Receipt: String?
    let storeKit2JSON: String?
    let countryCode: String?
    var synced: Bool
    /// Number of times the server explicitly rejected this payload. Persisted so retries stop
    /// across launches once `ASATools.maxPurchaseRejections` is reached.
    var rejectionCount: Int

    init(purchaseDate: Date,
         transactionId: String,
         productId: String,
         storeKit1Receipt: String?,
         storeKit2JSON: String?,
         countryCode: String?,
         synced: Bool = false,
         rejectionCount: Int = 0) {
        self.purchaseDate = purchaseDate
        self.transactionId = transactionId
        self.productId = productId
        self.storeKit1Receipt = storeKit1Receipt
        self.storeKit2JSON = storeKit2JSON
        self.countryCode = countryCode
        self.synced = synced
        self.rejectionCount = rejectionCount
    }

    // Events persisted by earlier library versions do not have `rejectionCount`.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.purchaseDate = try container.decode(Date.self, forKey: .purchaseDate)
        self.transactionId = try container.decode(String.self, forKey: .transactionId)
        self.productId = try container.decode(String.self, forKey: .productId)
        self.storeKit1Receipt = try container.decodeIfPresent(String.self, forKey: .storeKit1Receipt)
        self.storeKit2JSON = try container.decodeIfPresent(String.self, forKey: .storeKit2JSON)
        self.countryCode = try container.decodeIfPresent(String.self, forKey: .countryCode)
        self.synced = try container.decodeIfPresent(Bool.self, forKey: .synced) ?? false
        self.rejectionCount = try container.decodeIfPresent(Int.self, forKey: .rejectionCount) ?? 0
    }
    
    func dictionaryRepresentation() -> [String: AnyHashable] {
        var result: Dictionary<String, AnyHashable> = [
            "transaction_date": self.purchaseDate.timeIntervalSince1970,
            "original_transaction_id": self.transactionId,
            "product_id": self.productId
        ]

        result["product_receipt"] = self.storeKit1Receipt
        result["store_kit_2_json"] = self.storeKit2JSON
        result["country_code"] = self.countryCode

        return result
    }
}
