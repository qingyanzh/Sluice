import Foundation
import os
import SluiceCodexShared

enum CodexUsageRefresh {
    typealias Usage = (quotas: [CodexQuota], resetCredits: CodexResetCredits?)
    typealias Query = @Sendable (CodexCredential) throws -> Usage

    static func run(in store: CodexAccountStore, indices: [Int], query: Query,
                    reuseBilling: Bool = false, now: Date = .now,
                    billing: @Sendable (CodexCredential) -> ChatGPTSubscription? = { _ in nil },
                    didUpdate: (Int) throws -> Void) throws {
        let current = try? store.currentCredential()
        let ordered = indices.filter { store.accounts[$0].id == current?.id }
            + indices.filter { store.accounts[$0].id != current?.id }
        for start in stride(from: 0, to: ordered.count, by: 2) {
            let batch = ordered[start..<min(start + 2, ordered.count)].map { index in
                let account = store.accounts[index]
                let credential = Result {
                    let value = try current.flatMap { $0.id == account.id ? $0 : nil }
                        ?? CodexCredential(store.vault.read(account.id))
                    guard value.id == account.id else { throw CodexFailure("账号凭据与记录不一致，重新保存账号") }
                    return value
                }
                return (index, account, credential)
            }
            let results = OSAllocatedUnfairLock(initialState: [Int: CodexAccount]())
            DispatchQueue.concurrentPerform(iterations: batch.count) { offset in
                let (index, original, credential) = batch[offset]
                var account = original
                do {
                    let value = try credential.get()
                    if value.usesAPIKey {
                        account.usage = []; account.checkedAt = nil; account.resetCredits = nil; account.subscription = nil; account.billingCheckedAt = nil
                        account.usageError = "API 按量计费，无五小时或周额度"
                    } else {
                        let usage = try query(value)
                        guard !usage.quotas.isEmpty else { throw CodexFailure("服务未提供该账号的用量数据") }
                        account.usage = usage.quotas; account.resetCredits = usage.resetCredits
                        let age = account.billingCheckedAt.map { now.timeIntervalSince($0) } ?? .infinity
                        let lifetime: TimeInterval = account.subscription == nil ? 180 : 1800
                        if !reuseBilling || age < 0 || age >= lifetime {
                            account.subscription = billing(value)
                            account.billingCheckedAt = now
                        }
                        account.checkedAt = now; account.usageError = nil
                    }
                } catch {
                    account.usageError = (error as? CodexFailure)?.message ?? "无法刷新用量，检查授权和网络后重试"
                }
                results.withLock { [account] in $0[index] = account }
            }
            for (index, account) in results.withLock({ $0 }) { store.accounts[index] = account }
            try store.save()
            try didUpdate(ordered.count - start - batch.count)
        }
    }
}
