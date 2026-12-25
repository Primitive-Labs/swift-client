import Foundation

/// A db3's sharing, as `client.db3.permissions(_:)`: its users' grants and
/// pending invitations, its groups' grants, its "anyone with the link" level,
/// its access requests and its public access. Each sharing call answers what
/// the same call on `client.documents` answers, over the db3's own routes;
/// public access is the db3's own.
///
/// A refusal throws the route's `HttpError`, its `serverCode` naming why:
/// 403 for a caller who may not share, 409 `DB3_SYNC_OFF_NO_SHARING` for a
/// grant on a sync-off db3, 409 `NOT_A_DB3` for a document that is not a db3.
///
/// ```swift
/// let sharing = client.db3.permissions(db3Id)
/// _ = try await sharing.set(.user(bobId, permission: "reader"))
/// try await sharing.setLinkAccess(.reader)
/// let people = try await sharing.list()
/// ```
public final class Db3PermissionsAPI: Sendable {
    /// The db3.
    /// - Stability: beta
    public let db3Id: String
    private let transport: any Transport
    /// The wait for a pending create of the db3.
    private let awaitCreate: @Sendable (String) async throws -> Void

    init(db3Id: String, transport: any Transport, awaitCreate: @escaping @Sendable (String) async throws -> Void = { _ in }) {
        self.db3Id = db3Id
        self.transport = transport
        self.awaitCreate = awaitCreate
    }

    private func path(_ suffix: String) throws -> String {
        "/db3/\(try URLEncoding.pathSegment(db3Id, name: "db3Id"))/\(suffix)"
    }

    // MARK: - Users

    /// The users with a direct grant on the db3.
    ///
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    /// - Stability: beta
    public func list() async throws -> [DocumentPermissionEntry] {
        try await awaitCreate(db3Id)
        return try await transport.request(method: .get, path: path("permissions"))
    }

    /// Grant or change users' levels: one user by id, one email (which
    /// invites someone not yet in the app), or several at once. Build
    /// `params` with `.user(...)`, `.email(...)` or `.batch(...)`.
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    ///
    /// - Parameter params: The grant or grants, with an optional notification email.
    /// - Stability: beta
    public func set(_ params: UpdatePermissionsData) async throws -> PermissionUpdateResult {
        try await awaitCreate(db3Id)
        return try await transport.request(method: .put, path: path("permissions"), body: params)
    }

    /// Remove a user's grant (a user id, or a string literal), or cancel a
    /// pending invitation (`.email(...)`). Removing your own grant keeps the
    /// db3's copy on this device readable; the room refuses the next subscribe.
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    ///
    /// - Parameter target: The user, or the invited email.
    /// - Throws: `JsBaoError` `.invalidArgument` for an empty user id or email,
    ///   before any request.
    /// - Stability: beta
    public func remove(_ target: DocumentPermissionTarget) async throws {
        // Every argument is checked before the wait, which can commit a pending create.
        let target = try removalPath(target)
        try await awaitCreate(db3Id)
        try await transport.send(method: .delete, path: target)
    }

    private func removalPath(_ target: DocumentPermissionTarget) throws -> String {
        switch target {
        case let .email(email):
            guard !email.isEmpty else {
                throw JsBaoError(code: .invalidArgument, message: "client.db3.permissions(id).remove: a userId or an email is required")
            }
            var query = URLQuery()
            query.append("email", email)
            return try path("permissions") + query.queryString
        case let .userId(userId):
            guard !userId.isEmpty else {
                throw JsBaoError(code: .invalidArgument, message: "client.db3.permissions(id).remove: a userId or an email is required")
            }
            return try path("permissions/\(URLEncoding.pathSegment(userId, name: "userId"))")
        }
    }

    /// The invitations sent by email that no one has accepted yet.
    ///
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    /// - Stability: beta
    public func listPendingInvitations() async throws -> [PendingInvitationEntry] {
        try await awaitCreate(db3Id)
        let answer: ItemsEnvelope<PendingInvitationEntry> = try await transport.request(method: .get, path: path("pending-invitations"))
        return answer.items
    }

    /// Revoke one pending invitation's grants on the db3: the `invitationId`
    /// that `listPendingInvitations()` lists. The invitation and its grants
    /// on other resources stay. Only the grant's grantor or an app owner or
    /// admin may revoke it; a refusal is thrown as an `HttpError`.
    ///
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    /// - Stability: beta
    public func revokePendingInvitation(_ invitationId: String) async throws -> PendingInvitationRevokeResult {
        let target = try path("pending-invitations/\(URLEncoding.pathSegment(invitationId, name: "invitationId"))")
        try await awaitCreate(db3Id)
        return try await transport.request(method: .delete, path: target)
    }

    // MARK: - Groups

    /// The groups granted the db3. Platform-managed groups (a `groupType`
    /// starting with `_`, such as the db3's app access) are left out unless
    /// `includeSystem`.
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    ///
    /// - Parameter includeSystem: List the platform-managed groups too.
    /// - Stability: beta
    public func listGroups(includeSystem: Bool = false) async throws -> [DocumentGroupPermissionEntry] {
        try await awaitCreate(db3Id)
        return try await transport.request(method: .get, path: path("group-permissions" + (includeSystem ? "?includeSystem=true" : "")))
    }

    /// Grant a group a level on the db3; granting it again changes the level.
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    ///
    /// - Parameter params: The group and the level.
    /// - Stability: beta
    public func grantGroup(_ params: GrantGroupPermissionParams) async throws -> DocumentGroupPermissionEntry {
        try await awaitCreate(db3Id)
        return try await transport.request(method: .post, path: path("group-permissions"), body: params)
    }

    /// Revoke a group's grant.
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    ///
    /// - Parameter groupId: The group.
    /// - Stability: beta
    public func revokeGroup(_ groupId: String) async throws -> SuccessResult {
        let target = try path("group-permissions/\(URLEncoding.pathSegment(groupId, name: "groupId"))")
        try await awaitCreate(db3Id)
        return try await transport.request(method: .delete, path: target)
    }

    // MARK: - Link access

    /// The db3's "anyone with the link" level; `linkAccess` is `nil` when it is off.
    ///
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    /// - Stability: beta
    public func getLinkAccess() async throws -> LinkAccessResult {
        try await awaitCreate(db3Id)
        return try await transport.request(method: .get, path: path("link-access"))
    }

    /// Let any signed-in member of the app who holds the db3's share link
    /// read it, or read and write it. Turning link access on issues a new
    /// link, answered as `link`; changing the level of a link that is on
    /// keeps its link. Members open the db3 with
    /// `client.db3.useLink(_:)`; the db3's id alone does not admit them.
    ///
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    ///
    /// - Parameter level: `.reader` or `.readWrite`.
    /// - Throws: `HttpError` 409 `LINK_ACCESS_CONFLICT` when another link
    ///   change landed while this one was decided: call it again.
    /// - Stability: beta
    @discardableResult
    public func setLinkAccess(_ level: DocumentLinkAccessLevel) async throws -> LinkAccessResult {
        try await awaitCreate(db3Id)
        return try await transport.request(method: .put, path: path("link-access"), body: ["level": level.rawValue])
    }

    /// Replace the db3's share link with a new one, keeping its level: the
    /// old link stops working at once, every connection to the db3 is
    /// dropped from sync, and members who hold a grant are re-admitted by it.
    /// The db3, its grants and its records are unchanged.
    ///
    /// ```swift
    /// let rotated = try await client.db3.permissions(db3Id).rotateLink()
    /// share(rotated.link)
    /// ```
    ///
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    /// - Throws: `HttpError` 409 `LINK_ACCESS_OFF` while link access is off
    ///   (turn it on with ``setLinkAccess(_:)``), 409 `LINK_ACCESS_CONFLICT`
    ///   when another link change landed meanwhile, 403 for a caller who may
    ///   not manage the link.
    /// - Stability: beta
    @discardableResult
    public func rotateLink() async throws -> LinkAccessResult {
        try await awaitCreate(db3Id)
        return try await transport.request(method: .post, path: path("link-access/rotate"), body: JSONValue.object([:]))
    }

    /// Turn link access off and retire the link; explicit grants are
    /// unaffected. Turning it on again issues a new link.
    ///
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    /// - Stability: beta
    @discardableResult
    public func clearLinkAccess() async throws -> LinkAccessResult {
        try await awaitCreate(db3Id)
        return try await transport.request(method: .delete, path: path("link-access"))
    }

    // MARK: - Public access

    /// Mark the db3 public at `.reader`, or clear it with `nil`. While the
    /// app's `signedOutAccess` is on, a server function may then serve it to
    /// callers who hold no sharing level on it, signed out included; public
    /// access never lets anyone open, sync, list or read it through a db3
    /// route. An app owner or admin only: a member, the db3's owner included,
    /// is refused 403.
    ///
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    ///
    /// ```swift
    /// let change = try await client.db3.permissions(db3Id).setPublicAccess(.reader)
    /// if !change.signedOutAccess { print("stored; honoured once signedOutAccess is on") }
    /// ```
    ///
    /// - Parameter level: `.reader`, or `nil` to clear it.
    /// - Stability: beta
    @discardableResult
    public func setPublicAccess(_ level: Db3PublicAccessLevel?) async throws -> Db3PublicAccessChange {
        try await awaitCreate(db3Id)
        let value: JSONValue = level.map { .string($0.rawValue) } ?? .null
        return try await transport.request(method: .put, path: path("public-access"), body: JSONValue.object(["level": value]))
    }

    // MARK: - Access requests

    /// Ask the db3's owner for access.
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    ///
    /// - Parameter options: The level asked for, a note, the URLs the
    ///   notification links to, and `sendEmail: false` to send none.
    /// - Stability: beta
    public func requestAccess(_ options: RequestAccessOptions) async throws -> DocumentAccessRequestResponse {
        try await awaitCreate(db3Id)
        return try await transport.request(method: .post, path: path("access-requests"), body: options)
    }

    /// The pending access requests (the db3's owner and app admins).
    ///
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    /// - Stability: beta
    public func listAccessRequests() async throws -> [DocumentAccessRequest] {
        try await awaitCreate(db3Id)
        return try await transport.request(method: .get, path: path("access-requests"))
    }

    /// Approve an access request, optionally at another level.
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    ///
    /// - Parameters:
    ///   - requestId: The request.
    ///   - options: The level to grant, and the URL the notification links to.
    /// - Stability: beta
    public func approveAccessRequest(_ requestId: String, options: ApproveAccessRequestOptions? = nil) async throws -> AccessRequestResult {
        let target = try path("access-requests/\(URLEncoding.pathSegment(requestId, name: "requestId"))/approve")
        try await awaitCreate(db3Id)
        return try await transport.request(method: .post, path: target, body: options ?? ApproveAccessRequestOptions())
    }

    /// Deny an access request.
    /// Waits first for a pending create of the db3 to commit: throws `.pendingCreate`
    /// offline or after 30 seconds, or the create's refusal (see ``Db3API``).
    ///
    /// - Parameters:
    ///   - requestId: The request.
    ///   - options: The URL the notification links to.
    /// - Stability: beta
    public func denyAccessRequest(_ requestId: String, options: DenyAccessRequestOptions? = nil) async throws -> AccessRequestResult {
        let target = try path("access-requests/\(URLEncoding.pathSegment(requestId, name: "requestId"))/deny")
        try await awaitCreate(db3Id)
        return try await transport.request(method: .post, path: target, body: options ?? DenyAccessRequestOptions())
    }
}
