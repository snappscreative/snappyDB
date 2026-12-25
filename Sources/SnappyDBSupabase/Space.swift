import Foundation

// MARK: - Space

/// Data that the members of a league, a club or a team share, from `supabase/spaces.sql` in the SnappyDB repo.
///
/// ```swift
/// let mine = try await Space.join(connection, code: code, name: name, details: ["mobile": mobile])   // pending until an admin approves
/// let league = Space(connection, id: mine.spaceID)
/// let games = Service<Game>(space: league)                                                           // the same calls as any Service
/// ```
/// The rules for each collection are set up in the database, once. Every call asks Supabase; keep a `Membership` in a `SingleValueService` for the next launch.
public struct Space: Sendable {

    // MARK: Public Properties
    public let connection: SupabaseConnection
    public let id: String

    public enum Role: String, Codable, Sendable {
        /// Approves and removes members, and writes every collection.
        case admin
        case member
    }

    public enum Status: String, Codable, Sendable {
        /// Waits for an admin, and can read nothing yet.
        case pending
        case approved
    }

    /// Someone in the space. `details` is what only they and the admins can see, such as a mobile number.
    public struct Member: Codable, Identifiable, Hashable, Sendable {
        public let id: String
        public let name: String
        public let role: Role
        public let status: Status
        public let details: [String: String]

        public var isApproved: Bool { status == .approved }
        public var isAdmin: Bool { isApproved && role == .admin }
    }

    /// The signed-in user's place in a space. `me.id` is the `memberID` for a `MemberKeyed` object.
    public struct Membership: Codable, Hashable, Sendable {
        public let spaceID: String
        public let spaceName: String
        public let me: Member
    }

    // MARK: Private Properties
    private var api: SupabaseAPI { SupabaseAPI(connection: connection) }

    // MARK: init
    public init(_ connection: SupabaseConnection, id: String) {
        self.connection = connection
        self.id = id.lowercased()
    }

    // MARK: Joining

    /// Asks to join the space with this code, and waits for an admin. Capitals and spaces around the code don't matter.
    /// Someone already in the space keeps their role and approval; their name changes, and their `details` when given.
    public static func join(_ connection: SupabaseConnection, code: String, name: String, details: [String: String]? = nil) async throws -> Membership {
        let joined = try await SupabaseAPI(connection: connection).rows("snappy_space_join", ["p_code": code, "p_name": name, "p_details": details ?? NSNull()]).first?["space_id"] as? String
        guard let mine = try await mine(connection).first(where: { $0.spaceID == joined }) else { throw SnappyError.notMember }
        return mine
    }

    /// Every space the user is in, waiting ones included, such as at launch.
    public static func mine(_ connection: SupabaseConnection) async throws -> [Membership] {
        let api = SupabaseAPI(connection: connection)
        guard let me = try await api.signedIn()?.user else { throw SnappyError.notSignedIn }
        return try await api.rows("snappy_space_mine").map {
            Membership(spaceID: $0["space_id"] as? String ?? "", spaceName: $0["space_name"] as? String ?? "", me: member($0, id: me))
        }
    }

    // MARK: Me

    /// The user's place in the space now, nil when they aren't in it. Ask again while they wait for an admin.
    public func membership() async throws -> Membership? {
        try await Space.mine(connection).first { $0.spaceID == id }
    }

    /// The user's own name, and their details; nil keeps them.
    public func updateMe(name: String, details: [String: String]? = nil) async throws {
        try await api.rpc("snappy_space_update_me", ["p_space": id, "p_name": name, "p_details": details ?? NSNull()])
    }

    /// Takes the user out of the space. What they wrote stays.
    public func leave() async throws {
        guard let me = try await api.signedIn()?.user else { throw SnappyError.notSignedIn }
        try await remove(me)
    }

    // MARK: Admins

    /// Everyone in the space, in the order they joined.
    public func members() async throws -> [Member] {
        try await api.rows("snappy_space_people", ["p_space": id]).map { Space.member($0, id: $0["user_id"] as? String ?? "") }
    }

    public func approve(_ memberID: String) async throws {
        try await set(memberID, status: .approved)
    }

    /// Back to waiting: their device drops the space's data at its next call.
    public func setPending(_ memberID: String) async throws {
        try await set(memberID, status: .pending)
    }

    public func setRole(_ role: Role, for memberID: String) async throws {
        try await set(memberID, role: role)
    }

    /// Also for a registration nobody wants. What they wrote stays.
    public func remove(_ memberID: String) async throws {
        try await api.rpc("snappy_space_remove_member", ["p_space": id, "p_user": memberID])
    }

    /// What people type to join; nil when nobody can.
    public func code() async throws -> String? {
        try await SupabaseAPI.value(api.rpc("snappy_space_code", ["p_space": id])) as? String
    }

    /// A new join code of at least 6 characters, or nil so nobody can join. Members stay.
    public func setCode(_ code: String?) async throws {
        try await api.rpc("snappy_space_set_code", ["p_space": id, "p_code": code ?? NSNull()])
    }

    // MARK: Private

    private func set(_ memberID: String, status: Status? = nil, role: Role? = nil) async throws {
        try await api.rpc("snappy_space_set_member", ["p_space": id, "p_user": memberID, "p_status": status?.rawValue ?? NSNull(), "p_role": role?.rawValue ?? NSNull()])
    }

    // A role or status from a later version gives the least
    private static func member(_ row: [String: Any], id: String) -> Member {
        Member(id: id.lowercased(), name: row["name"] as? String ?? "",
               role: (row["role"] as? String).flatMap(Role.init) ?? .member,
               status: (row["status"] as? String).flatMap(Status.init) ?? .pending,
               details: (row["details"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String ?? ($0 as? NSNumber)?.stringValue })
    }
}

// MARK: - MemberKeyed

/// One object per member and parent, such as an RSVP for a night or a rating of it, for a collection whose write rule is `owner`.
/// The database refuses any other id, so nobody answers twice or for someone else.
///
/// ```swift
/// struct Rsvp: MemberKeyed {
///     let parentID, memberID: String
///     var response: Response
///     static var storageName: String { "Rsvp" }
/// }
/// ```
public protocol MemberKeyed: Storable where ID == String {
    /// What it belongs to, such as the night's id.
    var parentID: String { get }
    /// From `membership.me.id`.
    var memberID: String { get }
}

public extension MemberKeyed {

    var id: String { Self.id(parentID: parentID, memberID: memberID) }

    static func id(parentID: String, memberID: String) -> String { "\(parentID):\(memberID)" }
}
