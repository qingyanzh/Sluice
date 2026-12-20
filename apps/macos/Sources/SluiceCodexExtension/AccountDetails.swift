import Foundation
import SluiceCodexShared

extension ChatGPTBilling {
    private static func date(_ raw: Any?) -> Date? {
        if let seconds = raw as? Double, (1_000_000...4_102_444_800).contains(seconds) {
            return Date(timeIntervalSince1970: seconds)
        }
        guard let text = raw as? String else { return nil }
        return (try? Date(text, strategy: .iso8601)) ??
            (try? Date(text, strategy: .iso8601.year().month().day()))
    }

    static func parse(_ data: Data, accountID: String) -> ChatGPTSubscription? {
        typealias Object = [String: Any]
        guard let root = try? JSONSerialization.jsonObject(with: data) as? Object,
              let accounts = root["accounts"] as? Object, let record = accounts[accountID] as? Object else { return nil }
        let entitlement = record["entitlement"] as? Object ?? [:]
        let account = record["account"] as? Object ?? [:]
        var value = ChatGPTSubscription()
        value.expires = date(entitlement["expires_at"])
        value.renews = date(entitlement["renews_at"])
        value.cancels = date(entitlement["cancels_at"])
        value.period = entitlement["billing_period"] as? String
        value.currency = entitlement["billing_currency"] as? String
        value.plan = entitlement["subscription_plan"] as? String ?? account["plan_type"] as? String
        value.delinquent = entitlement["is_delinquent"] as? Bool
        value.trial = account["is_trial"] as? Bool
        value.structure = account["structure"] as? String
        value.role = account["account_user_role"] as? String
        value.created = date(account["created_time"])
        value.willRenew = record.values.compactMap { ($0 as? Object)?["will_renew"] as? Bool }.first
        return value
    }
}

import os

// The refresh worker uses a synchronous RPC interface. Bound the optional lookup per batch.
final class ChatGPTBilling: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func read(_ credential: CodexCredential) -> ChatGPTSubscription? {
        guard !credential.usesAPIKey, [credential.accessToken, credential.accountID].allSatisfy({
            $0.utf8.allSatisfy { (33...126).contains($0) }
        }) else { return nil }
        var request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/accounts/check/v4-2023-04-27")!)
        request.setValue("Bearer " + credential.accessToken, forHTTPHeaderField: "Authorization")
        request.setValue(credential.accountID, forHTTPHeaderField: "chatgpt-account-id")
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = 4
        let session = URLSession(configuration: config, delegate: ChatGPTBilling(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<ChatGPTSubscription?>(initialState: nil)
        session.dataTask(with: request) { @Sendable data, response, error in
            defer { done.signal() }
            guard error == nil, let data, (response as? HTTPURLResponse)?.statusCode == 200 else { return }
            let subscription = parse(data, accountID: credential.accountID)
            result.withLock { $0 = subscription }
        }.resume()
        guard done.wait(timeout: .now() + 5) == .success else { return nil }
        return result.withLock { $0 }
    }
}
