import Foundation
import Synchronization
import Testing
@testable import SnappyDB
@testable import SnappyDBAdvanced
@testable import SnappyDBSupabase

// MARK: - Models

private struct Game: Storable {
    let id: String
    var score: Int

    static var storageName: String { "Game" }
}

private struct Rsvp: MemberKeyed {
    let parentID, memberID: String
    var response: String

    static var storageName: String { "Rsvp" }
}

private struct Rating: MemberKeyed {
    let parentID, memberID: String
    var stars: Int

    static var storageName: String { "Rating" }
}

private struct TaskV1: Storable {
    let id: Int
    var title: String

    static var storageName: String { "Task" }
}

private struct Unruled: Storable {
    let id: String

    static var storageName: String { "Unruled" }
}

// What keepSynced reported
private final class Errors: Sendable {
    private let list = Mutex<[SnappyError?]>([])

    var all: [SnappyError?] { list.withLock { $0 } }

    func add(_ error: any Error) {
        list.withLock { $0.append(error as? SnappyError) }
    }
}

// MARK: - League

// A space with an organiser, org, and two members, ann and bo
private struct League {
    let space = MockSpace()
    let server: MockSupabase

    init() {
        server = MockSupabase(space: space)
    }

    func connection(_ user: String) -> SupabaseConnection {
        server.connection(user: user)
    }

    func space(_ user: String) -> Space {
        Space(connection(user), id: MockSpace.id.uppercased())
    }

    func open<T: Storable>(_ type: T.Type, _ user: String, _ location: Location = tempLocation()) -> Service<T> {
        let space = space(user)
        return Service<T>(.shared(id: space.connection.url.absoluteString, space: space.id), location: location, remote: SpaceClient(connection: space.connection, space: space.id, collection: T.storageName), environment: environment(wipes: WipeCounter()))
    }
}

// The semaphore signals on a thread of its own, so no test task blocks
private func reached(_ entered: DispatchSemaphore) async {
    await withCheckedContinuation { continuation in
        onThread {
            entered.wait()
            continuation.resume()
        }
    }
}

// What a call throws, nil when it doesn't
private func failure(_ body: () async throws -> Void) async -> SnappyError? {
    do {
        try await body()
        return nil
    } catch {
        return error as? SnappyError
    }
}

// MARK: - Tests

@Suite struct SpaceTests {

    private let league = League()

    @Test func joiningWaitsForAnAdmin() async throws {
        let connection = league.connection("cy")
        await #expect(throws: SnappyError.wrongCode) { try await Space.join(connection, code: "SUMMER", name: "Cy") }
        await #expect(throws: SnappyError.nameRequired) { try await Space.join(connection, code: "WINTER-26", name: " ") }
        #expect(try await Space.mine(connection).isEmpty)
        let mine = try await Space.join(connection, code: " winter-26 ", name: "Cy", details: ["mobile": "555-0101"])
        #expect(mine == Space.Membership(spaceID: MockSpace.id, spaceName: "League", me: Space.Member(id: "cy", name: "Cy", role: .member, status: .pending, details: ["mobile": "555-0101"])))
        let games = league.open(Game.self, "cy")
        await #expect(throws: SnappyError.pendingApproval) { try await games.sync() }
        await #expect(throws: SnappyError.notAllowed) { try await league.space("ann").approve("cy") }
        try await league.space("org").approve("cy")
        #expect(try await Space(connection, id: mine.spaceID).membership()?.me.isApproved == true)
        try await games.sync()
        #expect(try await league.space("org").members().last?.details == ["mobile": "555-0101"])
        #expect(try await Space.join(connection, code: "WINTER-26", name: "Cyril").me.details == ["mobile": "555-0101"])
    }

    @Test func adminsManageTheSpace() async throws {
        let org = league.space("org")
        #expect(try await org.code() == "WINTER-26")
        try await org.setCode(nil)
        #expect(try await org.code() == nil)
        await #expect(throws: SnappyError.lastAdmin) { try await org.leave() }
        try await org.setRole(.admin, for: "ann")
        #expect(try await league.space("ann").membership()?.me.isAdmin == true)
        try await org.setPending("ann")
        try await org.remove("bo")
        try await org.updateMe(name: "Organiser")
        #expect(try await org.members().map { "\($0.name)/\($0.status)" } == ["Organiser/approved", "Ann/pending"])
        #expect(try await league.space("bo").membership() == nil)
        try await league.space("ann").leave()
        #expect(league.space.with { $0.people.map(\.id) } == ["org"])
    }

    @Test func membersReadWhatTheAdminWrites() async throws {
        let org = league.open(Game.self, "org"), ann = league.open(Game.self, "ann")
        try await org.save(Game(id: "g1", score: 1))
        try await org.save(Game(id: "g2", score: 2), to: .remote)
        try await ann.sync()
        #expect(try await ann.fetchAll().map(\.score) == [1, 2])
        #expect(try await ann.fetch(from: .remoteOnly).objects.count == 2)
        #expect(try await ann.count(from: .remoteOnly).value == 2)
        try await org.delete(Game(id: "g1", score: 1), to: .remote)
        try await ann.sync()
        #expect(try await ann.fetchAll().map(\.id) == ["g2"])
    }

    @Test func aRefusedChangeIsUndoneAndTheRestIsSaved() async throws {
        league.space.put("Game", "\"g1\"", ["id": "g1", "score": 1])
        let ann = league.open(Game.self, "ann")
        try await ann.sync()
        try await ann.save([Game(id: "g1", score: 99), Game(id: "g9", score: 9)])
        #expect(try await ann.fetchAll().map(\.score) == [99, 9])
        await #expect(throws: SnappyError.notAllowed) { try await ann.sync() }
        #expect(try await ann.fetchAll().map(\.score) == [1])
        #expect(try await ann.pendingCount() == 0)
        try await ann.sync() // told once, and nothing is stuck

        league.space.with { $0.trigger = { $0["parentID"] as? String == "past" ? "rsvp_closed" : nil } }
        let rsvps = league.open(Rsvp.self, "ann")
        try await rsvps.save([Rsvp(parentID: "past", memberID: "ann", response: "yes"), Rsvp(parentID: "n2", memberID: "ann", response: "yes")])
        #expect(await failure { try await rsvps.sync() }?.reason == "rsvp_closed")
        #expect(try await rsvps.fetchAll().map(\.parentID) == ["n2"])
        #expect(await failure { try await rsvps.save(Rsvp(parentID: "past", memberID: "ann", response: "yes"), to: .remote) }?.reason == "rsvp_closed")
    }

    @Test func aRefusalDuringAReadIsToldAtTheNextSync() async throws {
        let ann = league.open(Game.self, "ann")
        try await ann.save(Game(id: "g9", score: 9))
        #expect(try await ann.fetch(from: .remoteOnly).objects.isEmpty)
        #expect(try await ann.fetchAll().isEmpty)
        await #expect(throws: SnappyError.notAllowed) { try await ann.sync() }
        try await ann.sync()
    }

    @Test func anEditMadeWhileAnotherIsRefusedStaysQueued() async throws {
        let ann = league.open(Rsvp.self, "ann")
        league.space.with { $0.trigger = { $0["response"] as? String == "yes" ? "no" : nil } }
        let gate = league.server.hold("/rest/v1/rpc/snappy_space_save")
        try await ann.save(Rsvp(parentID: "n1", memberID: "ann", response: "yes"))
        let first = Task { await failure { try await ann.sync() } }
        await reached(gate.entered)
        try await ann.save(Rsvp(parentID: "n1", memberID: "ann", response: "no"))
        gate.release.signal()
        #expect(await first.value == .refused)
        #expect(try await ann.fetchAll().map(\.response) == ["no"])
        try await ann.sync()
        #expect(try await ann.pendingCount() == 0)
        #expect(league.space.with { $0.rows.values.map { $0.payload?["response"] as? String } } == ["no"])
    }

    @Test func everyMemberHasOneAnswer() async throws {
        let ann = league.open(Rsvp.self, "ann"), bo = league.open(Rsvp.self, "bo")
        try await ann.save(Rsvp(parentID: "n1", memberID: "ann", response: "yes"))
        try await bo.save(Rsvp(parentID: "n1", memberID: "bo", response: "no"))
        try await ann.sync()
        try await bo.sync()
        try await ann.sync()
        #expect(try await ann.fetchAll().map(\.response) == ["yes", "no"])
        try await ann.save(Rsvp(parentID: "n1", memberID: "ann", response: "maybe"), to: .remote)
        #expect(league.space.with { $0.rows.count } == 2)
        #expect(try await ann.fetch(with: Rsvp.id(parentID: "n1", memberID: "ann"))?.response == "maybe")
        await #expect(throws: SnappyError.notAllowed) { try await ann.save(Rsvp(parentID: "n1", memberID: "bo", response: "yes"), to: .remote) }
        #expect(try await ann.fetch(with: "n1:bo")?.response == "no")
    }

    @Test func aNewRolePullsFromTheStartAndAnOldOneForgets() async throws {
        for who in ["ann", "bo"] { try await league.open(Rating.self, who).save(Rating(parentID: "n1", memberID: who, stars: 3), to: .remote) }
        let bo = league.open(Rating.self, "bo")
        try await bo.sync()
        #expect(try await bo.fetchAll().map(\.memberID) == ["bo"])
        league.space.with { $0.calls = [] }
        try await bo.sync()
        #expect(league.space.with { $0.calls } == ["snappy_space_pull"])
        league.space.with { $0["bo"]?.role = "admin" }
        try await bo.sync()
        #expect(try await bo.fetchAll().map(\.memberID) == ["ann", "bo"])
        league.space.with { $0["bo"]?.role = "member" }
        try await bo.save(Rating(parentID: "n2", memberID: "bo", stars: 5))
        try await bo.sync()
        #expect(try await bo.fetchAll().map(\.id) == ["n1:bo", "n2:bo"])
        league.space.with { $0.calls = [] }
        try await bo.sync()
        #expect(league.space.with { $0.calls } == ["snappy_space_pull"]) // the position is good again
    }

    @Test func anObjectSavedDuringAPullFromTheStartStays() async throws {
        let bo = league.open(Rating.self, "bo")
        try await bo.save(Rating(parentID: "n1", memberID: "bo", stars: 3), to: .remote)
        try await bo.sync()
        league.space.with { $0["bo"]?.role = "admin" }
        let gate = league.server.hold("/rest/v1/rpc/snappy_space_pull")
        let sync = Task { try await bo.sync() }
        await reached(gate.entered)
        try await bo.save(Rating(parentID: "n2", memberID: "bo", stars: 4))
        gate.release.signal()
        try await sync.value
        #expect(try await bo.fetchAll().map(\.id) == ["n1:bo", "n2:bo"])
        try await bo.sync()
        #expect(league.space.with { $0.rows.count } == 2)
    }

    @Test func aPullFromTheStartGoesThroughEveryPage() async throws {
        let bo = league.open(Rating.self, "bo")
        try await bo.save(Rating(parentID: "n0", memberID: "bo", stars: 1), to: .remote)
        try await bo.sync()
        for index in 0..<1203 { league.space.put("Rating", "\"p\(index):ann\"", ["parentID": "p\(index)", "memberID": "ann", "stars": 1], owner: "ann") }
        league.space.with { $0["bo"]?.role = "admin" }
        try await bo.sync()
        #expect(try await bo.count() == 1204)
    }

    @Test func aRemovedMembersDeviceKeepsNothing() async throws {
        league.space.put("Game", "\"g1\"", ["id": "g1", "score": 1])
        let ann = league.open(Game.self, "ann")
        try await ann.sync()
        var changes = try await ann.changes().makeAsyncIterator()
        #expect(await changes.next()?.count == 1)
        try await ann.save(Game(id: "g2", score: 2))
        league.server.fail(.offline)
        await #expect(throws: SnappyError.unreachable) { try await ann.sync() }
        #expect(try await ann.fetchAll().count == 2)
        league.server.fail(nil)
        league.space.with { $0["ann"] = nil }
        await #expect(throws: SnappyError.notMember) { _ = try await ann.fetch(from: .remoteFirst) }
        #expect(try await ann.fetchAll().isEmpty)
        #expect(try await ann.pendingCount() == 0)
        #expect(await changes.next()?.isEmpty == true)
        // Back in: everything comes again
        league.space.with { $0["ann"] = MockSpace.Person(name: "Ann") }
        try await ann.sync()
        #expect(try await ann.fetchAll().count == 1)
    }

    @Test func personalDataNeverMovesIntoASpace() async throws {
        let location = tempLocation()
        try await fileService(Game.self, location).save(Game(id: "mine", score: 1))
        let shared = league.open(Game.self, "org", location)
        try await shared.sync()
        #expect(try await shared.fetchAll().isEmpty)
        #expect(league.space.with { $0.rows.isEmpty })
        #expect(try await fileService(Game.self, location).fetchAll().count == 1)
        #expect(FileManager.default.fileExists(atPath: try location.url().appendingPathComponent("Game.\(MockSpace.id).remote.sqlite").path))
    }

    @Test func versionsWorkAsInPersonalSync() async throws {
        league.space.put("Task", "1", ["id": 1, "name": "new"], version: 2)
        let old = league.open(TaskV1.self, "ann")
        try await old.save([TaskV1(id: 1, title: "mine"), TaskV1(id: 2, title: "fine")])
        await #expect(throws: SnappyError.newerVersion(2)) { try await old.sync() }
        #expect(try await old.pendingCount() == 1)
        #expect(league.space.with { $0.rows.count } == 2)
        #expect(try await old.fetch(with: 1)?.title == "mine")
    }

    @Test func aMissingRuleSaysSo() async throws {
        let error = await failure { try await league.open(Unruled.self, "ann").sync() }
        #expect(error == .notAllowed)
        #expect(error?.localizedDescription.contains("no rule for the collection Unruled") == true)
    }

    @Test func keepSyncedGoesOnAfterErrors() async throws {
        let ann = league.open(Game.self, "ann")
        let errors = Errors()
        league.server.fail(.offline)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await ann.keepSynced(every: .seconds(1)) { errors.add($0) } }
            while errors.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            league.server.fail(nil)
            league.space.put("Game", "\"g1\"", ["id": "g1", "score": 1])
            while try await ann.fetchAll().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            group.cancelAll()
        }
        #expect(errors.all.allSatisfy { $0 == .unreachable })
    }
}
