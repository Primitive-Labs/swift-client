import Foundation

// MARK: - ResourceMetadataAPI

/// Deprecated: resource metadata is deprecated. For users, groups and
/// collections it was removed: use user properties for per-user data, and a
/// db3 database keyed by the group or collection id for group or collection
/// data, instead. Database metadata stays, through the `…ForDatabase` methods.
///
/// Sub-API for reading and writing typed database metadata
/// (`client.resourceMetadata.*`). Mirrors the JS client's
/// `ResourceMetadataAPI` (`src/client/api/resourceMetadataApi.ts`)
/// method-for-method over the same REST endpoints.
///
/// Metadata is grouped into named **categories** defined by an app admin.
/// This namespace covers **values only**.
///
/// Reads are gated per category by its `readRule` and writes by its
/// `writeRule`, with an app-level owner/admin bypass; a resource-level
/// permission never bypasses. A denial surfaces as an `HttpError` with status
/// 403.
///
/// ```swift
/// _ = try await client.resourceMetadata.setForDatabase(
///     databaseId: databaseId,
///     category: "settings",
///     data: ["tier": "pro"]
/// )
///
/// let settings = try await client.resourceMetadata.getForDatabase(
///     databaseId: databaseId, category: "settings"
/// )
/// if settings.exists, case .string(let tier)? = settings.data["tier"] {
///     print(tier)  // "pro"
/// }
/// ```
///
/// Reads are point-in-time: metadata changes are not pushed to clients, so poll
/// on whatever interval the use case's freshness needs.
public final class ResourceMetadataAPI: @unchecked Sendable {
    private let transport: any Transport

    /// Designated initializer — the typed transport spine.
    public init(transport: any Transport) {
        self.transport = transport
    }

    #if PRIMITIVE_EXPERIMENTAL_APIS
    // MARK: - Paths

    /// Percent-encodes a free-text path parameter before it is interpolated
    /// into a path, the convention every sub-API follows — the
    /// transport assembles the path from segments and does not escape them
    /// (`HttpClient.buildURLRequest` sets `.percentEncodedPath`, which passes
    /// its input through verbatim).
    ///
    /// Routes through the shared `URLEncoding.encodeComponent`, which
    /// escapes everything outside the `encodeURIComponent` unreserved set — the
    /// same bytes the JS client's `encodeURIComponent` puts on the wire
    /// (`src/client/api/resourceMetadataApi.ts`). In particular a `/` inside a
    /// `resourceType` / `resourceId` / `category` is sent as `%2F` rather than
    /// splitting into extra path segments and routing to a different endpoint.
    private func escape(_ segment: String) -> String {
        URLEncoding.encodeComponent(segment)
    }

    private func resourcePath(_ resourceType: String, _ resourceId: String) -> String {
        "/resources/\(escape(resourceType))/\(escape(resourceId))"
    }

    private func categoryPath(
        _ resourceType: String,
        _ resourceId: String,
        _ category: String
    ) -> String {
        "/resources/\(escape(resourceType))/\(escape(resourceId))/metadata/\(escape(category))"
    }

    #if PRIMITIVE_SOFT_DELETED_APIS
    // MARK: - Single read / write

    /// Read one resource's metadata for one category.
    ///
    /// Succeeds with `exists == false` and empty `data` when nothing has been
    /// written yet. Throws `HttpError` with status 404 when the category is not
    /// defined for the resource type, and 403 when the category's `readRule`
    /// denies the caller.
    /// - Stability: experimental
    /// - SoftDeleted: 2026-12-04
    @available(*, deprecated, message: "Use user properties for per-user data, and a db3 database keyed by the group or collection id for group or collection data, instead. (api-surface-stability)")
    public func get(
        resourceType: String,
        resourceId: String,
        category: String
    ) async throws -> ResourceMetadataReadResult {
        try await transport.request(
            method: .get,
            path: categoryPath(resourceType, resourceId, category)
        )
    }

    /// Write (full replace) one resource's metadata for one category.
    ///
    /// This is a replace, not a merge: keys absent from `data` are removed. The
    /// data is validated against the category's schema, and the category's
    /// `writeRule` gates the write (403 on denial).
    /// - Stability: experimental
    /// - SoftDeleted: 2026-12-04
    @available(*, deprecated, message: "Use user properties for per-user data, and a db3 database keyed by the group or collection id for group or collection data, instead. (api-surface-stability)")
    public func set(
        resourceType: String,
        resourceId: String,
        category: String,
        data: [String: JSONValue]
    ) async throws -> ResourceMetadataWriteResult {
        try await transport.request(
            method: .put,
            path: categoryPath(resourceType, resourceId, category),
            body: ResourceMetadataWriteRequest(data: data)
        )
    }

    // MARK: - Batch read

    /// Read metadata for many resources in one call — the fan-out a listing
    /// view would otherwise do one request per row.
    ///
    /// Bounded at 50 resources and 200 resource/category pairs per call;
    /// exceeding either limit fails the whole call with 400 `BATCH_TOO_LARGE`.
    /// Otherwise this is a partial-success call: per-item 403/404 problems come
    /// back as structured `ok: false` entries and do **not** throw.
    /// - Stability: experimental
    /// - SoftDeleted: 2026-12-04
    @available(*, deprecated, message: "Use user properties for per-user data, and a db3 database keyed by the group or collection id for group or collection data, instead. (api-surface-stability)")
    public func getBatch(
        requests: [ResourceMetadataBatchRequestItem]
    ) async throws -> ResourceMetadataBatchResult {
        try await transport.request(
            method: .post,
            path: "/resources/metadata/batch",
            body: ResourceMetadataBatchRequest(requests: requests)
        )
    }

    // MARK: - Reverse resolve

    /// Look a resource up by the value of a category's unique field — the
    /// reverse of a metadata read. Useful for mapping an external identifier (a
    /// payment provider's customer ID, an SSO subject, an imported record key)
    /// back onto the resource that owns it.
    ///
    /// A value no readable resource owns comes back with `resourceId == nil` —
    /// a miss is a success, not an error. The category's `readRule` is applied
    /// to the resolved resource, and a denied read returns that same miss
    /// shape, so the response body never reveals whether a value you may not
    /// read exists. Only the body is indistinguishable: a denied resolve does
    /// the rule evaluation a miss skips, so it is not constant-time.
    ///
    /// Throws `HttpError` with status 400 and `serverCode == "NOT_UNIQUE_FIELD"`
    /// when `key` is not the category's active unique field — a configuration
    /// error, deliberately distinct from a miss — and 404 when the category is
    /// not defined for the resource type.
    ///
    /// ```swift
    /// let hit = try await client.resourceMetadata.resolve(
    ///     resourceType: "user",
    ///     category: "billing",
    ///     key: "stripeCustomerId",
    ///     value: "cus_ABC"
    /// )
    /// if let owner = hit.resolved {
    ///     print(owner.resourceId)  // the user that owns the value
    /// }
    /// ```
    /// - Stability: experimental
    /// - SoftDeleted: 2026-12-04
    @available(*, deprecated, message: "Use user properties for per-user data, and a db3 database keyed by the group or collection id for group or collection data, instead. (api-surface-stability)")
    public func resolve(
        resourceType: String,
        category: String,
        key: String,
        value: String
    ) async throws -> ResourceMetadataResolveResult {
        try await transport.request(
            method: .post,
            path: "/metadata/resolve",
            body: ResourceMetadataResolveRequest(
                resourceType: resourceType,
                category: category,
                key: key,
                value: value
            )
        )
    }

    // MARK: - List / delete

    /// List every stored metadata category on one resource.
    ///
    /// Only categories the caller may read are returned (each gated by its
    /// `readRule`, with the app-level owner/admin bypass); a resource with no
    /// metadata comes back with an empty `categories` array rather than an
    /// error.
    /// - Stability: experimental
    /// - SoftDeleted: 2026-12-04
    @available(*, deprecated, message: "Use user properties for per-user data, and a db3 database keyed by the group or collection id for group or collection data, instead. (api-surface-stability)")
    public func list(
        resourceType: String,
        resourceId: String
    ) async throws -> ResourceMetadataListResult {
        try await transport.request(
            method: .get,
            path: "\(resourcePath(resourceType, resourceId))/metadata"
        )
    }

    /// Delete one resource's metadata for one category.
    ///
    /// The category's `writeRule` gates the delete (403 on denial). Idempotent:
    /// deleting an item that does not exist succeeds with `deleted == false`
    /// rather than failing with 404.
    /// - Stability: experimental
    /// - SoftDeleted: 2026-12-04
    @available(*, deprecated, message: "Use user properties for per-user data, and a db3 database keyed by the group or collection id for group or collection data, instead. (api-surface-stability)")
    public func delete(
        resourceType: String,
        resourceId: String,
        category: String
    ) async throws -> ResourceMetadataDeleteResult {
        try await transport.request(
            method: .delete,
            path: categoryPath(resourceType, resourceId, category)
        )
    }
    #endif

    // MARK: - Database metadata

    private func databaseCategoryPath(_ databaseId: String, _ category: String) -> String {
        "/resources/database/\(escape(databaseId))/metadata/\(escape(category))"
    }

    /// Read one database's metadata for one category.
    ///
    /// Succeeds with `exists == false` and empty `data` when nothing has been
    /// written yet. Throws `HttpError` with status 404 when the category is not
    /// defined for databases, and 403 when the category's `readRule` denies the
    /// caller.
    /// - Stability: experimental
    @available(*, deprecated, message: "Use user properties for per-user data, and a db3 database keyed by the group or collection id for group or collection data, instead. (api-surface-stability)")
    public func getForDatabase(
        databaseId: String,
        category: String
    ) async throws -> ResourceMetadataReadResult {
        try await transport.request(method: .get, path: databaseCategoryPath(databaseId, category))
    }

    /// Write (full replace) one database's metadata for one category.
    ///
    /// The data is validated against the category's schema, and the category's
    /// `writeRule` gates the write (403 on denial).
    /// - Stability: experimental
    @available(*, deprecated, message: "Use user properties for per-user data, and a db3 database keyed by the group or collection id for group or collection data, instead. (api-surface-stability)")
    public func setForDatabase(
        databaseId: String,
        category: String,
        data: [String: JSONValue]
    ) async throws -> ResourceMetadataWriteResult {
        try await transport.request(
            method: .put,
            path: databaseCategoryPath(databaseId, category),
            body: ResourceMetadataWriteRequest(data: data)
        )
    }

    /// List every stored metadata category on one database.
    ///
    /// Only categories the caller may read are returned; a database with no
    /// metadata comes back with an empty `categories` array.
    /// - Stability: experimental
    @available(*, deprecated, message: "Use user properties for per-user data, and a db3 database keyed by the group or collection id for group or collection data, instead. (api-surface-stability)")
    public func listForDatabase(databaseId: String) async throws -> ResourceMetadataListResult {
        try await transport.request(method: .get, path: "/resources/database/\(escape(databaseId))/metadata")
    }

    /// Delete one database's metadata for one category.
    ///
    /// The category's `writeRule` gates the delete (403 on denial). Idempotent:
    /// deleting an item that does not exist succeeds with `deleted == false`.
    /// - Stability: experimental
    @available(*, deprecated, message: "Use user properties for per-user data, and a db3 database keyed by the group or collection id for group or collection data, instead. (api-surface-stability)")
    public func deleteForDatabase(
        databaseId: String,
        category: String
    ) async throws -> ResourceMetadataDeleteResult {
        try await transport.request(method: .delete, path: databaseCategoryPath(databaseId, category))
    }
    #endif
}
