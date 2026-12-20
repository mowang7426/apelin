import ApelinProtocol
import Foundation

/// Model groups decide which model answers next, so an empty one must still be
/// stored: the user creates it first, then fills it from its own page.
func runModelGroupTests() {
    let suite = "wiki.qaq.apelin.tests.modelGroups." + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else {
        require(false, "could not make a scratch defaults suite")
        return
    }
    defer { defaults.removePersistentDomain(forName: suite) }

    // A brand-new group has no members and must survive a read.
    require(ModelGroupStore.groups(in: defaults).isEmpty)
    let empty = ModelGroupStore.makeGroup(name: "  gongyi  ")
    require(empty.name == "gongyi" && empty.members.isEmpty, "a new group trims its name and starts empty")
    ModelGroupStore.setGroups([empty], in: defaults)
    let stored = ModelGroupStore.groups(in: defaults)
    require(stored.count == 1 && stored.first?.id == empty.id, "an empty group is still listed after saving")
    require(ModelGroupStore.group(empty.id, in: stored)?.name == "gongyi")

    // A list this build cannot read is set aside, not overwritten on the next save.
    defaults.set(Data("not json".utf8), forKey: "modelGroups")
    require(ModelGroupStore.groups(in: defaults).isEmpty)
    require(defaults.data(forKey: "modelGroups.unreadable") != nil, "unreadable groups are kept beside the key")
    ModelGroupStore.setGroups([empty], in: defaults)
    require(defaults.data(forKey: "modelGroups.unreadable") == nil, "a good save clears the backup")
    require(ModelGroupStore.groups(in: defaults).count == 1)

    // A blank name falls back instead of storing nothing.
    require(ModelGroupStore.makeGroup(name: "   ").name == String(localized: "New Group"))
    require(ModelGroupStore.makeGroup(name: String(repeating: "x", count: 80)).name.count == ModelGroupStore.maximumNameLength)

    // One model cannot stand in for anything yet; two can.
    let solo = ModelGroup(id: UUID(), name: "Solo", members: [ModelGroupMember(provider: .openAI, model: "gpt-4o")])
    let pair = ModelGroup(id: UUID(), name: "Pair", members: [
        ModelGroupMember(provider: .openAI, model: "gpt-4o"),
        ModelGroupMember(provider: .deepSeek, model: "deepseek-chat"),
    ])
    require(ModelGroupStore.readyGroups(in: [empty, solo]).isEmpty, "a group with fewer than two models cannot fail over")
    require(ModelGroupStore.readyGroups(in: [empty, solo, pair]).map(\.id) == [pair.id])

    // The standby is the next member, and the last one wraps to the first.
    let first = ModelGroupMember(provider: .openAI, model: "gpt-4o")
    let second = ModelGroupMember(provider: .deepSeek, model: "deepseek-chat")
    require(ModelGroupStore.successor(after: first, in: pair) == second)
    require(ModelGroupStore.successor(after: second, in: pair) == first, "the last member wraps around")
    require(ModelGroupStore.successor(after: first, in: solo) == nil, "a lone member has no standby")

    // Authentication errors from relays must advance just like exhausted quota.
    for reason in [ApelinError.Reason.authentication, .quota, .rateLimit, .server, .timeout, .network] {
        require(ModelGroupStore.canFailOver(after: reason))
    }
    let terminalReasons: [ApelinError.Reason?] = [nil, .offline, .contextOverflow, .unstopped]
    for reason in terminalReasons {
        require(!ModelGroupStore.canFailOver(after: reason))
    }
    let third = ModelGroupMember(provider: .openAI, model: "backup")
    let chain = ModelGroup(id: UUID(), name: "Chain", members: [first, second, third])
    var tried: Set<String> = [ModelGroupStore.memberKey(first)]
    require(ModelGroupStore.nextUntried(after: first, in: chain, tried: tried) == second)
    tried.insert(ModelGroupStore.memberKey(second))
    require(ModelGroupStore.nextUntried(after: first, in: chain, tried: tried) == third, "skip a standby that could not start")
    require(ModelGroupStore.nextUntried(after: second, in: chain, tried: tried) == third)
    tried.insert(ModelGroupStore.memberKey(third))
    require(ModelGroupStore.nextUntried(after: third, in: chain, tried: tried) == nil, "stop after trying every member once")
    require(ModelGroupStore.nextUntried(after: first, in: solo, tried: []) == nil)
    require(ModelGroupStore.nextUntried(after: first, in: empty, tried: []) == nil)

    // Several models join in the order they were picked, without duplicates.
    var batch = ModelGroupStore.makeGroup(name: "Batch")
    ModelGroupStore.setGroups([batch], in: defaults)
    let picked = [second, first, second]
    let joined = ModelGroupStore.add(picked, to: batch.id, in: defaults)
    require(joined == [second, first], "a repeated pick is added once, in pick order")
    batch = ModelGroupStore.group(batch.id, in: ModelGroupStore.groups(in: defaults)) ?? batch
    require(batch.members == [second, first])
    require(ModelGroupStore.add([first], to: batch.id, in: defaults).isEmpty, "a model already in the group is not added twice")

    // The limit stops a batch at sixteen members.
    var full = ModelGroupStore.makeGroup(name: "Full")
    ModelGroupStore.setGroups([full], in: defaults)
    let many = (0 ..< ModelGroupStore.maximumMembers + 4).map { ModelGroupMember(provider: .openAI, model: "m\($0)") }
    require(ModelGroupStore.add(many, to: full.id, in: defaults).count == ModelGroupStore.maximumMembers)
    full = ModelGroupStore.group(full.id, in: ModelGroupStore.groups(in: defaults)) ?? full
    require(full.members.count == ModelGroupStore.maximumMembers)
}
