//
//  ASATools+updateUserId.swift
//  ASATools
//
//  Created by Vladislav Dugnist on 2/16/23.
//

import Foundation

extension ASATools {
    /// After this many explicit server rejections of the same new ID, stop retrying it. The ID stays
    /// pending (the public `userID` still returns it); requests keep using the ID the server knows.
    internal static let maxUserIdSyncRejections = 10

    func syncNewUserIdIfNeeded(completion: ((Bool) -> ())?) -> Bool {
        self.userIdLock.lock()
        let oldUserId = self.lockedStoredUserID()
        var pendingUserId = UserDefaults.standard.string(forKey: ASATools.newUserIdDefaultsKey)
        if pendingUserId == oldUserId {
            // The ID was changed and then set back before the change reached the server.
            UserDefaults.standard.removeObject(forKey: ASATools.newUserIdDefaultsKey)
            pendingUserId = nil
        }
        self.userIdLock.unlock()

        guard let newUserId = pendingUserId,
              let apiToken = self.apiToken,
              !self.isApplicationTokenInvalid(apiToken),
              !self.isSyncingUserId,
              !self.isSyncingPurchases,
              // The attribution request registers the current ID with the server; wait for it.
              !self.isAttributing,
              !self.userIdSyncGaveUp(on: newUserId),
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
                if error == nil,
                   let data = data,
                   let responseJSON = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: AnyObject] {
                    status = responseJSON["status"] as? String
                }

                if status == ASATools.applicationTokenInvalidStatus {
                    self.markApplicationTokenInvalid(apiToken)
                    completion?(false)
                    return
                }

                guard status == "ok" else {
                    // An explicit answer from the server (or a permanent 4xx) will not change on retry.
                    let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
                    let definitive = status != nil
                        || ((400..<500).contains(statusCode) && statusCode != 408 && statusCode != 429)
                    if definitive {
                        self.noteUserIdSyncRejection(newUserId)
                    }

                    // Callers retry from their completion, so the backoff has to be set before calling it.
                    self.userIdSyncAttempts += 1
                    let delay = min(pow(2.0, Double(self.userIdSyncAttempts)), 300.0)
                    self.userIdSyncNotBefore = Date().addingTimeInterval(delay)
                    completion?(false)
                    return
                }

                self.userIdSyncAttempts = 0
                self.userIdSyncNotBefore = nil
                self.resetUserIdSyncRejections()
                self.userIdLock.lock()
                UserDefaults.standard.set(newUserId, forKey: ASATools.userIdDefaultsKey)
                // The host may have set yet another ID while this request was in flight: keep it
                // pending, the completion's sync sends it next.
                if UserDefaults.standard.string(forKey: ASATools.newUserIdDefaultsKey) == newUserId {
                    UserDefaults.standard.removeObject(forKey: ASATools.newUserIdDefaultsKey)
                }
                self.userIdLock.unlock()
                completion?(true)
            }
        }.resume()
        return true
    }

    private func userIdSyncGaveUp(on newUserId: String) -> Bool {
        let defaults = UserDefaults.standard
        return defaults.string(forKey: ASATools.userIdSyncRejectedIdDefaultsKey) == newUserId
            && defaults.integer(forKey: ASATools.userIdSyncRejectionsDefaultsKey) >= ASATools.maxUserIdSyncRejections
    }

    /// Rejections are counted per new ID: setting a different ID starts over.
    private func noteUserIdSyncRejection(_ newUserId: String) {
        let defaults = UserDefaults.standard
        var count = 1
        if defaults.string(forKey: ASATools.userIdSyncRejectedIdDefaultsKey) == newUserId {
            count = defaults.integer(forKey: ASATools.userIdSyncRejectionsDefaultsKey) + 1
        }
        defaults.set(newUserId, forKey: ASATools.userIdSyncRejectedIdDefaultsKey)
        defaults.set(count, forKey: ASATools.userIdSyncRejectionsDefaultsKey)
    }

    internal func resetUserIdSyncRejections() {
        UserDefaults.standard.removeObject(forKey: ASATools.userIdSyncRejectedIdDefaultsKey)
        UserDefaults.standard.removeObject(forKey: ASATools.userIdSyncRejectionsDefaultsKey)
    }
}
