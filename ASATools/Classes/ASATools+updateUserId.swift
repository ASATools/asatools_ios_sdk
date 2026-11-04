//
//  ASATools+updateUserId.swift
//  ASATools
//
//  Created by Vladislav Dugnist on 2/16/23.
//

import Foundation

extension ASATools {
    func syncNewUserIdIfNeeded(completion: ((Bool) -> ())?) -> Bool {
        let oldUserId = self.userID
        guard let newUserId = UserDefaults.standard.string(forKey: ASATools.newUserIdDefaultsKey),
              newUserId != oldUserId,
              let apiToken = self.apiToken,
              !self.isApplicationTokenInvalid(apiToken),
              !self.isSyncingUserId,
              !self.isSyncingPurchases,
              !(self.libInitialized && !self.attributionCompleted),
              (self.userIdSyncNotBefore ?? .distantPast) <= Date()
        else {
            return false
        }
        
        self.isSyncingUserId = true
        
        let parameters = [
            "old_user_id": oldUserId,
            "new_user_id": newUserId,
            "application_token": apiToken,
            "lib_version": ASATools.libVersion
        ]

        var request = URLRequest(url: URL(string: "https://asa.tools/api/attribution/update_user_id")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-type")
        request.httpBody = try! JSONSerialization.data(withJSONObject: parameters, options: [])
        URLSession.shared.dataTask(with: request) { data, response, error in
            self.queue.async {
                self.isSyncingUserId = false

                var status: String? = nil
                if let data = data,
                   let responseJSON = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: AnyObject] {
                    status = responseJSON["status"] as? String
                }

                if status == ASATools.applicationTokenInvalidStatus {
                    self.markApplicationTokenInvalid(apiToken)
                    completion?(false)
                    return
                }

                guard status == "ok" else {
                        // Callers retry from their completion, so the backoff has to be set before calling it.
                        self.userIdSyncAttempts += 1
                        let delay = min(pow(2.0, Double(self.userIdSyncAttempts)), 300.0)
                        self.userIdSyncNotBefore = Date().addingTimeInterval(delay)
                        completion?(false)
                        return
                      }

                self.userIdSyncAttempts = 0
                self.userIdSyncNotBefore = nil
                UserDefaults.standard.set(newUserId, forKey: ASATools.userIdDefaultsKey)
                UserDefaults.standard.removeObject(forKey: ASATools.newUserIdDefaultsKey)
                completion?(true)
            }
        }.resume()
        return true
    }
}
