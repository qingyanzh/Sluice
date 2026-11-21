import Foundation

/// Batch operations use physical line IDs from one draft snapshot. Build and
/// validate every replacement first, so a failed edit never leaves a partial draft.
extension StructuredConfig {
    struct BatchPatch {
        var policy: String?
        var options: String?
        var groupType: String?
        var url: String?
        var interval: String?

        var isEmpty: Bool { policy == nil && options == nil && groupType == nil && url == nil && interval == nil }
    }

    enum BatchError: LocalizedError {
        case invalidSelection, invalidFields, referencedGroups, networkStrategy
        var errorDescription: String? {
            switch self {
            case .invalidSelection: "选择已失效，请重新选择"
            case .invalidFields: "请填写有效字段，字段不能包含换行，测试间隔必须为非负整数"
            case .referencedGroups: "所选策略组仍被规则或其他策略组引用，请先修改引用"
            case .networkStrategy: "网络环境策略请单独编辑，设置默认出口和匹配条件"
            }
        }
    }

    mutating func applyBatch(_ patch: BatchPatch, to ids: Set<Int>, in section: String) throws {
        guard ["Rule", "Proxy Group"].contains(section), !ids.isEmpty, !patch.isEmpty else { throw BatchError.invalidSelection }
        if section == "Rule" {
            let entries = rules.filter { ids.contains($0.id) }
            guard entries.count == ids.count else { throw BatchError.invalidSelection }
            let validPolicies = Set(policies)
            let updates = try entries.compactMap { entry -> (Int, String)? in
                var rule = entry.value
                if let policy = patch.policy { rule.policy = Self.trim(policy) }
                if let options = patch.options { rule.options = Self.trim(options) }
                guard validPolicies.contains(rule.policy), !rule.serialised.contains("\r"), !rule.serialised.contains("\n"),
                      Rule(line: rule.serialised) == rule else { throw BatchError.invalidFields }
                return rule == entry.value ? nil : (entry.id, rule.serialised)
            }
            replaceEntries(updates)
        } else {
            let entries = strategyGroups.filter { ids.contains($0.id) }
            guard entries.count == ids.count else { throw BatchError.invalidSelection }
            let updates = try entries.compactMap { entry -> (Int, String)? in
                var group = entry.value
                if group.isSubnet && (patch.groupType != nil || patch.url != nil || patch.interval != nil) { throw BatchError.networkStrategy }
                if patch.groupType == "subnet" { throw BatchError.networkStrategy }
                if let type = patch.groupType { group.type = type }
                if let url = patch.url { group.url = Self.trim(url) }
                if let interval = patch.interval { group.interval = Self.trim(interval) }
                guard Group.strategyTypes.contains(group.type.lowercased()),
                      !group.serialised.contains("\r"), !group.serialised.contains("\n"), !group.url.contains(","),
                      group.interval.isEmpty || UInt64(group.interval) != nil,
                      Group(line: group.serialised) == group, group.strategyValidationError == nil else { throw BatchError.invalidFields }
                return group == entry.value ? nil : (entry.id, group.serialised)
            }
            replaceEntries(updates)
        }
    }

    mutating func deleteBatch(_ ids: Set<Int>, in section: String) throws {
        guard ["Rule", "Proxy Group"].contains(section) else { throw BatchError.invalidSelection }
        let valid = Set(section == "Rule" ? rules.map(\.id) : groups.map(\.id))
        guard !ids.isEmpty, ids.isSubset(of: valid) else { throw BatchError.invalidSelection }
        if section != "Rule" {
            let names = Set(groups.filter { ids.contains($0.id) }.map { $0.value.name })
            guard !rules.contains(where: { names.contains($0.value.policy) }),
                  !groups.contains(where: { !ids.contains($0.id) && !names.isDisjoint(with: $0.value.referencedPolicies) })
            else { throw BatchError.referencedGroups }
        }
        removeEntries(at: ids)
    }

    /// Move selected blocks one row while retaining their relative order and the
    /// comments/newlines at each physical slot. Return the selection's new IDs.
    /// Moves `selected` (keeping their order) in front of `target`, or to the end when
    /// `target` is nil; returns where they are now. Dragging rows uses this.
    mutating func moveBatch(_ selected: Set<Int>, before target: Int?, in section: String) -> Set<Int> {
        let ids = section == "Rule" ? rules.map(\.id) : strategyGroups.map(\.id)
        guard ["Rule", "Proxy Group"].contains(section), !selected.isEmpty, selected.isSubset(of: Set(ids)) else { return selected }
        if let target, selected.contains(target) { return selected }
        let moving = ids.filter { selected.contains($0) }
        var origins = ids.filter { !selected.contains($0) }
        let index = target.flatMap { origins.firstIndex(of: $0) } ?? origins.count
        origins.insert(contentsOf: moving, at: index)
        guard origins != ids else { return selected }
        let previous = self
        for (slot, origin) in zip(ids, origins) { copyEntry(from: previous, at: origin, to: slot) }
        return Set(zip(ids, origins).compactMap { selected.contains($0.1) ? $0.0 : nil })
    }

    mutating func moveBatch(_ selected: Set<Int>, by offset: Int, in section: String) -> Set<Int> {
        let ids = section == "Rule" ? rules.map(\.id) : strategyGroups.map(\.id)
        guard ["Rule", "Proxy Group"].contains(section), (offset == -1 || offset == 1),
              selected.isSubset(of: Set(ids)) else { return selected }
        var origins = ids
        if offset < 0 {
            for i in origins.indices.dropFirst() where selected.contains(origins[i]) && !selected.contains(origins[i - 1]) {
                origins.swapAt(i, i - 1)
            }
        } else {
            for i in origins.indices.dropLast().reversed() where selected.contains(origins[i]) && !selected.contains(origins[i + 1]) {
                origins.swapAt(i, i + 1)
            }
        }
        let previous = self
        for (slot, origin) in zip(ids, origins) { copyEntry(from: previous, at: origin, to: slot) }
        return Set(zip(ids, origins).compactMap { selected.contains($0.1) ? $0.0 : nil })
    }
}
