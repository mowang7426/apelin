import ApelinProtocol
import Foundation

extension Notification.Name {
    static let modelGroupsChanged = Notification.Name("wiki.qaq.apelin.modelGroupsChanged")
}

/// One model inside a group. When its provider stops answering, the next entry
/// takes over the same conversation.
struct ModelGroupMember: Codable, Equatable {
    var provider: AgentProvider
    var model: String
}

/// A named, ordered list of models from any providers. The first member is the
/// one used right now; the rest are standbys.
struct ModelGroup: Codable, Equatable {
    var id: UUID
    var name: String
    var members: [ModelGroupMember]

    var primary: ModelGroupMember? { members.first }
}

/// Groups live in UserDefaults beside the enabled-model lists. They hold only
/// provider names and model identifiers, never keys.
enum ModelGroupStore {
    private static let key = "modelGroups"
    /// The last list this build could not decode, kept for recovery.
    private static let unreadableKey = "modelGroups.unreadable"
    private static let automaticKey = "modelGroups.automaticFailover"
    static let maximumMembers = 16
    static let maximumNameLength = 40

    static var groups: [ModelGroup] {
        get { groups(in: .standard) }
        set { setGroups(newValue, in: .standard) }
    }

    static func groups(in defaults: UserDefaults) -> [ModelGroup] {
        let data = defaults.data(forKey: key)
        guard let data else { return [] }
        guard let decoded = try? JSONDecoder().decode([ModelGroup].self, from: data) else {
            // Keep the old bytes beside the key so a later write cannot erase
            // groups this build does not understand.
            defaults.set(data, forKey: unreadableKey)
            return []
        }
        return decoded
    }

    static func setGroups(_ value: [ModelGroup], in defaults: UserDefaults) {
        // A new group has no members yet; keep it so models can be added to it.
        defaults.set(try? JSONEncoder().encode(value), forKey: key)
        defaults.removeObject(forKey: unreadableKey)
        NotificationCenter.default.post(name: .modelGroupsChanged, object: nil)
    }

    /// Whether a turn that hits a provider error is retried on the next member.
    static var automaticFailover: Bool {
        get { automaticFailover(in: .standard) }
        set { setAutomaticFailover(newValue, in: .standard) }
    }

    static func automaticFailover(in defaults: UserDefaults) -> Bool {
        guard defaults.object(forKey: automaticKey) != nil else { return true }
        return defaults.bool(forKey: automaticKey)
    }

    static func setAutomaticFailover(_ value: Bool, in defaults: UserDefaults) {
        defaults.set(value, forKey: automaticKey)
        NotificationCenter.default.post(name: .modelGroupsChanged, object: nil)
    }

    static func group(id: UUID) -> ModelGroup? {
        group(id, in: groups)
    }

    static func group(_ id: UUID, in list: [ModelGroup]) -> ModelGroup? {
        list.first { $0.id == id }
    }

    /// Groups that can actually stand in for each other.
    static func readyGroups() -> [ModelGroup] {
        readyGroups(in: groups)
    }

    static func readyGroups(in list: [ModelGroup]) -> [ModelGroup] {
        list.filter { $0.members.count > 1 }
    }

    static func isMember(_ selection: ComposerModelSelection, of group: ModelGroup) -> Bool {
        group.members.contains { $0.provider == selection.provider && $0.model == selection.model }
    }

    /// The group the composer currently sits in, if any.
    static func activeGroup(for selection: ComposerModelSelection?) -> ModelGroup? {
        guard let selection else { return nil }
        return groups.first { isMember(selection, of: $0) }
    }

    /// The member that follows `current` in `group`, or the first member when
    /// `current` is not part of it.
    static func successor(after current: ModelGroupMember, in group: ModelGroup) -> ModelGroupMember? {
        guard let index = group.members.firstIndex(where: { $0.provider == current.provider && $0.model == current.model }) else {
            return group.primary
        }
        let next = group.members[(index + 1) % group.members.count]
        return next == current ? nil : next
    }

    /// Provider failures that another configured member may recover from.
    static func canFailOver(after reason: ApelinError.Reason?) -> Bool {
        guard let reason else { return false }
        return [.network, .timeout, .authentication, .server, .rateLimit, .quota].contains(reason)
    }

    static func memberKey(_ member: ModelGroupMember) -> String {
        "\(member.provider.rawValue)|\(member.model)"
    }

    /// Scans once in group order; never returns the failed or an attempted member.
    static func nextUntried(after current: ModelGroupMember, in group: ModelGroup, tried: Set<String>) -> ModelGroupMember? {
        guard let index = group.members.firstIndex(of: current), group.members.count > 1 else { return nil }
        for offset in 1 ..< group.members.count {
            let member = group.members[(index + offset) % group.members.count]
            if member != current && !tried.contains(memberKey(member)) { return member }
        }
        return nil
    }

    @discardableResult
    static func addGroup(name: String) -> ModelGroup {
        let group = makeGroup(name: name)
        var all = groups
        all.append(group)
        groups = all
        return group
    }

    /// A named group with no models yet. It is stored as-is, so the user can
    /// open it and add the models it should stand by for.
    static func makeGroup(name: String) -> ModelGroup {
        ModelGroup(id: UUID(), name: cleanedName(name, fallback: String(localized: "New Group")), members: [])
    }

    static func rename(_ id: UUID, to name: String) {
        update(id) { $0.name = cleanedName(name, fallback: $0.name) }
    }

    static func remove(_ id: UUID) {
        groups = groups.filter { $0.id != id }
    }

    /// Appends a model unless the group already holds it.
    @discardableResult
    static func add(_ member: ModelGroupMember, to id: UUID) -> Bool {
        var added = false
        update(id) { group in
            guard group.members.count < maximumMembers,
                  !group.members.contains(where: { $0.provider == member.provider && $0.model == member.model })
            else { return }
            group.members.append(member)
            added = true
        }
        return added
    }

    /// Adds several models in the order given, skipping duplicates and
    /// stopping at the member limit. Returns what was actually added.
    @discardableResult
    static func add(_ members: [ModelGroupMember], to id: UUID, in defaults: UserDefaults = .standard) -> [ModelGroupMember] {
        var added: [ModelGroupMember] = []
        update(id, in: defaults) { group in
            for member in members where group.members.count < maximumMembers {
                guard !group.members.contains(where: { $0.provider == member.provider && $0.model == member.model }) else { continue }
                group.members.append(member)
                added.append(member)
            }
        }
        return added
    }

    static func remove(_ member: ModelGroupMember, from id: UUID) {
        update(id) { $0.members.removeAll { $0.provider == member.provider && $0.model == member.model } }
    }

    /// Moves a member one place up or down. Returns whether it moved.
    @discardableResult
    static func move(_ member: ModelGroupMember, by offset: Int, in id: UUID) -> Bool {
        var moved = false
        update(id) { group in
            guard let index = group.members.firstIndex(where: { $0.provider == member.provider && $0.model == member.model }) else { return }
            let target = index + offset
            guard group.members.indices.contains(target) else { return }
            group.members.swapAt(index, target)
            moved = true
        }
        return moved
    }

    private static func update(_ id: UUID, in defaults: UserDefaults = .standard, _ change: (inout ModelGroup) -> Void) {
        var all = groups(in: defaults)
        guard let index = all.firstIndex(where: { $0.id == id }) else { return }
        change(&all[index])
        setGroups(all, in: defaults)
    }

    private static func cleanedName(_ name: String, fallback: String) -> String {
        let cleaned = name.unicodeScalars
            .map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : String(cleaned.prefix(maximumNameLength))
    }
}
