import Foundation
import PKContracts
import PKTestSupport
@testable import PositronicKit
import Testing

private struct SaveFailure: Error {}

/// Runs one hook at a chosen suspension point of the wrapped store.
private actor HookedTimelineStore: TimelinePersistenceProtocol {
    private let base = InMemoryTimelinePersistence()
    private var afterFetch: (@Sendable () async throws -> Void)?
    private var afterFetchAll: (@Sendable () async throws -> Void)?
    private var afterSave: (@Sendable () async throws -> Void)?
    private var failsNextSave = false
    nonisolated var isDurable: Bool { false }

    func hookNextFetch(_ hook: @escaping @Sendable () async throws -> Void) { afterFetch = hook }
    func hookNextFetchAll(_ hook: @escaping @Sendable () async throws -> Void) { afterFetchAll = hook }
    func hookNextSave(_ hook: @escaping @Sendable () async throws -> Void) { afterSave = hook }

    func failNextSave() { failsNextSave = true }

    func saveTimeline(_ timeline: TimelineRecord) async throws {
        if failsNextSave { failsNextSave = false; throw SaveFailure() }
        try await base.saveTimeline(timeline)
        if let hook = afterSave { afterSave = nil; try await hook() }
    }
    func fetchTimeline(id: UUID) async throws -> TimelineRecord? {
        let value = try await base.fetchTimeline(id: id)
        if let hook = afterFetch { afterFetch = nil; try await hook() }
        return value
    }
    func fetchAllTimelines(includeArchived: Bool) async throws -> [TimelineRecord] {
        let value = try await base.fetchAllTimelines(includeArchived: includeArchived)
        if let hook = afterFetchAll { afterFetchAll = nil; try await hook() }
        return value
    }
    func deleteTimeline(id: UUID) async throws { try await base.deleteTimeline(id: id) }
}

/// Overlaps two operations: the second starts while the first is suspended inside the store.
///
/// An operation that ignores the Timeline lane finishes during the pause, which exposes the lost
/// update. One that respects the lane stays queued, so the pause is bounded.
private struct Overlap {
    private let signal = AsyncStream.makeStream(of: Void.self)

    /// Install this as the store hook of the first operation.
    func pause() async throws {
        signal.continuation.finish()
        try await Task.sleep(for: .milliseconds(200))
    }

    /// Install this as the second operation's child task.
    func whilePaused(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        for await _ in signal.stream {}
        try await operation()
    }
}

@Suite("Timeline changes do not overwrite each other (#442)", .tags(.unit), .timeLimit(.minutes(1)))
struct TimelineLostUpdateTests {
    private struct Fixture {
        let store = HookedTimelineStore()
        let agents = InMemoryAgentStore()
        let overlap = Overlap()
        let timelines: TimelineManager
        let manager: AgentManager
        let agent: Agent
        let id: UUID

        init() async throws {
            let messages = InMemoryMessageStore()
            let workspaces = InMemoryWorkspacePersistence()
            timelines = TimelineManager(
                stores: .init(
                    timelineStore: store, messageStore: messages, workspaceStore: workspaces,
                    workspaceBindingRepository: InMemoryWorkspaceBindingRepository(),
                    runtimeRepository: InMemoryTimelineRuntimeRepository()
                ),
                workspaceProfile: .noWorkspace
            )
            manager = AgentManager(
                repository: DefaultWorkspaceCatalog(
                    workspaceRoot: FileManager.default.temporaryDirectory, workspacePersistence: workspaces
                ),
                stores: .init(
                    agentStore: agents, timelineStore: store, messageStore: messages, workspaceStore: workspaces
                ),
                timelineManager: timelines
            )
            agent = Agent(name: "Agent", description: "A", privateTimelineID: UUID())
            try await agents.saveAgent(agent)
            id = try await timelines.createTimeline(title: "old").id
        }

        /// Checks the stored record, and that the cache matches it.
        func expect(title: String, attached: UUID?) async throws {
            let record = try #require(try await store.fetchTimeline(id: id))
            #expect(record.title == title)
            #expect(record.attachedAgentID == attached)
            let cached = try #require(await timelines.timeline(id: id))
            #expect(cached.title == title)
            #expect(cached.attachedAgentID == attached)
        }
    }

    @Test("a rename during attach keeps both changes")
    func renameDuringAttach() async throws {
        let f = try await Fixture()
        await f.store.hookNextSave { try await f.overlap.pause() }
        async let second: Void = f.overlap.whilePaused {
            try await f.timelines.updateTimelineTitle(f.id, title: "new")
        }
        try await f.manager.attach(agentID: f.agent.id, to: f.id)
        try await second
        try await f.expect(title: "new", attached: f.agent.id)
    }

    @Test("a rename during detach keeps both changes")
    func renameDuringDetach() async throws {
        let f = try await Fixture()
        try await f.manager.attach(agentID: f.agent.id, to: f.id)
        await f.store.hookNextFetch { try await f.overlap.pause() }
        async let second: Void = f.overlap.whilePaused {
            try await f.timelines.updateTimelineTitle(f.id, title: "new")
        }
        try await f.manager.detach(agentID: f.agent.id, from: f.id)
        try await second
        try await f.expect(title: "new", attached: nil)
    }

    @Test("an attach during a rename keeps both changes")
    func attachDuringRename() async throws {
        let f = try await Fixture()
        await f.store.hookNextSave { try await f.overlap.pause() }
        async let second: Void = f.overlap.whilePaused {
            try await f.manager.attach(agentID: f.agent.id, to: f.id)
        }
        try await f.timelines.updateTimelineTitle(f.id, title: "new")
        try await second
        try await f.expect(title: "new", attached: f.agent.id)
    }

    @Test("a rename during forced Agent deletion keeps both changes")
    func renameDuringForcedDeletion() async throws {
        let f = try await Fixture()
        try await f.manager.attach(agentID: f.agent.id, to: f.id)
        await f.store.hookNextFetchAll { try await f.overlap.pause() }
        async let second: Void = f.overlap.whilePaused {
            try await f.timelines.updateTimelineTitle(f.id, title: "new")
        }
        try await f.manager.deleteAgent(id: f.agent.id, force: true)
        try await second
        try await f.expect(title: "new", attached: nil)
    }

    @Test("a rename during Agent retirement keeps the private Timeline archived")
    func renameDuringRetirement() async throws {
        let f = try await Fixture()
        let privateID = f.agent.privateTimelineID
        try await f.store.saveTimeline(TimelineRecord(
            id: privateID, title: "old", attachedAgentID: f.agent.id, isPrivate: true
        ))
        await f.store.hookNextFetch { try await f.overlap.pause() }
        async let second: Void = f.overlap.whilePaused {
            try await f.timelines.updateTimelineTitle(privateID, title: "new")
        }
        try await f.manager.retireAgent(id: f.agent.id)
        try await second
        let record = try #require(try await f.store.fetchTimeline(id: privateID))
        #expect(record.title == "new")
        #expect(record.isArchived)
    }

    @Test("a failed rename leaves the stored and cached title unchanged")
    func failedRename() async throws {
        let f = try await Fixture()
        await f.store.failNextSave()
        await #expect(throws: SaveFailure.self) {
            try await f.timelines.updateTimelineTitle(f.id, title: "new")
        }
        try await f.expect(title: "old", attached: nil)
    }
}
