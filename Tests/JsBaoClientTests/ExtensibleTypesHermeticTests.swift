import XCTest
@testable import JsBaoClient

/// #6583 behaviors 4 to 6: the name-like types are extensible structs. Each
/// keeps a constant for every case it had as an enum, with the same raw
/// value; an unknown raw value is carried as itself instead of failing.
final class ExtensibleTypesHermeticTests: XCTestCase {

    private func encoded<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    private func decoded<T: Decodable>(_ type: T.Type, _ text: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(text.utf8))
    }

    // MARK: - Behavior 4

    func testDb3IndexKindKeepsItsKindsAddsGeoAndDecodesAnUnknownKindAsItself() throws {
        let expected: [(Db3IndexKind, String)] = [
            (.scalar, "scalar"), (.members, "members"), (.text, "text"), (.vector, "vector"), (.geo, "geo"),
        ]
        for (kind, raw) in expected {
            XCTAssertEqual(kind.rawValue, raw)
            XCTAssertEqual(Db3IndexKind(rawValue: raw), kind)
            XCTAssertEqual(try encoded(kind), "\"\(raw)\"")
            XCTAssertEqual(try decoded(Db3IndexKind.self, "\"\(raw)\""), kind)
        }
        XCTAssertEqual(Db3IndexKind.allCases, expected.map(\.0))
        let unknown = try decoded(Db3IndexKind.self, "\"hologram\"")
        XCTAssertEqual(unknown.rawValue, "hologram")
        XCTAssertFalse(Db3IndexKind.allCases.contains(unknown))
        XCTAssertEqual(try encoded(unknown), "\"hologram\"")
        XCTAssertEqual(Set([unknown, Db3IndexKind(rawValue: "hologram"), .geo]).count, 2)
    }

    // MARK: - Behavior 5

    func testPrimitiveFieldTypeKeepsItsTypesAddsGeoAndDecodesAnUnknownTypeAsItself() throws {
        let expected: [(PrimitiveFieldType, String)] = [
            (.string, "string"), (.number, "number"), (.boolean, "boolean"), (.date, "date"), (.id, "id"),
            (.stringset, "stringset"), (.json, "json"), (.vector, "vector"), (.geo, "geo"),
        ]
        for (type, raw) in expected {
            XCTAssertEqual(type.rawValue, raw)
            XCTAssertEqual(PrimitiveFieldType(rawValue: raw), type)
            XCTAssertEqual(try encoded(type), "\"\(raw)\"")
            XCTAssertEqual(try decoded(PrimitiveFieldType.self, "\"\(raw)\""), type)
        }
        XCTAssertEqual(PrimitiveFieldType.allCases, expected.map(\.0))
        let unknown = try decoded(PrimitiveFieldType.self, "\"hologram\"")
        XCTAssertEqual(unknown.rawValue, "hologram")
        XCTAssertFalse(PrimitiveFieldType.allCases.contains(unknown))
        XCTAssertEqual(try encoded(unknown), "\"hologram\"")
        XCTAssertEqual(Set([unknown, PrimitiveFieldType(rawValue: "hologram"), .geo]).count, 2)
    }

    // MARK: - Behavior 6

    /// Every code the enum had, with its raw value, copied from the enum before it became a struct.
    static let formerCodes: [(JsBaoErrorCode, String)] = [
            (.offline, "OFFLINE"),
            (.documentUnavailableOffline, "DOCUMENT_UNAVAILABLE_OFFLINE"),
            (.localOnlyUnsupportedOption, "LOCAL_ONLY_UNSUPPORTED_OPTION"),
            (.pendingCreate, "PENDING_CREATE"),
            (.accessDenied, "ACCESS_DENIED"),
            (.notFound, "NOT_FOUND"),
            (.aliasInvalid, "ALIAS_INVALID"),
            (.invalidArgument, "INVALID_ARGUMENT"),
            (.aliasUserRequired, "ALIAS_USER_REQUIRED"),
            (.aliasNotFound, "ALIAS_NOT_FOUND"),
            (.listTimeout, "LIST_TIMEOUT"),
            (.listUnavailableOffline, "LIST_UNAVAILABLE_OFFLINE"),
            (.unavailable, "UNAVAILABLE"),
            (.websocketNotConnected, "WEBSOCKET_NOT_CONNECTED"),
            (.integrationNotFound, "INTEGRATION_NOT_FOUND"),
            (.integrationSecretMissing, "INTEGRATION_SECRET_MISSING"),
            (.integrationRequestInvalid, "INTEGRATION_REQUEST_INVALID"),
            (.integrationProxyFailed, "INTEGRATION_PROXY_FAILED"),
            (.functionWaitTimeout, "FUNCTION_WAIT_TIMEOUT"),
            (.networkTimeout, "NETWORK_TIMEOUT"),
            (.connectionDisabled, "CONNECTION_DISABLED"),
            (.noLocalAndNoNetwork, "NO_LOCAL_AND_NO_NETWORK"),
            (.networkRequiresAutostart, "NETWORK_REQUIRES_AUTOSTART"),
            (.channelSubscribeFailed, "CHANNEL_SUBSCRIBE_FAILED"),
            (.format2StorageUnavailable, "FORMAT2_STORAGE_UNAVAILABLE"),
            (.format2QueryScope, "FORMAT2_QUERY_SCOPE"),
            (.format2ModelNotHydrated, "FORMAT2_MODEL_NOT_HYDRATED"),
            (.snapshotManifestInvalid, "SNAPSHOT_MANIFEST_INVALID"),
            (.snapshotManifestUnsupported, "SNAPSHOT_MANIFEST_UNSUPPORTED"),
            (.documentOfflineWindowExpired, "DOCUMENT_OFFLINE_WINDOW_EXPIRED"),
            (.documentFormatMismatch, "DOCUMENT_FORMAT_MISMATCH"),
            (.agentSessionNoActiveTurn, "AGENT_SESSION_NO_ACTIVE_TURN"),
            (.documentFormatUnsupported, "DOCUMENT_FORMAT_UNSUPPORTED"),
            (.documentConstraintViolated, "DOCUMENT_CONSTRAINT_VIOLATED"),
            (.documentEpochFrozen, "DOCUMENT_EPOCH_FROZEN"),
            (.documentStorePurged, "DOCUMENT_STORE_PURGED"),
            (.documentEpochBudget, "DOCUMENT_EPOCH_BUDGET"),
            (.documentEntryTooLarge, "DOCUMENT_ENTRY_TOO_LARGE"),
            (.documentEntryInvalid, "DOCUMENT_ENTRY_INVALID"),
            (.documentEpochNotOpen, "DOCUMENT_EPOCH_NOT_OPEN"),
            (.writeAccessDenied, "WRITE_ACCESS_DENIED"),
            (.agentSessionUploadUnknown, "AGENT_SESSION_UPLOAD_UNKNOWN"),
            (.agentSessionUploadCancelled, "AGENT_SESSION_UPLOAD_CANCELLED"),
            (.agentSessionUploadIdentityChanged, "AGENT_SESSION_UPLOAD_IDENTITY_CHANGED"),
            (.db3PageTooLarge, "DB3_PAGE_TOO_LARGE"),
            (.db3ReadyTimeout, "DB3_READY_TIMEOUT"),
            (.db3AccessRefused, "DB3_ACCESS_REFUSED"),
            (.db3PendingWrites, "DB3_PENDING_WRITES"),
            (.db3Held, "DB3_HELD"),
            (.db3Disposed, "DB3_DISPOSED"),
            (.notADb3, "NOT_A_DB3"),
            (.db3NotResident, "DB3_NOT_RESIDENT"),
            (.db3ConditionNotMet, "DB3_CONDITION_NOT_MET"),
            (.db3RecordNotFound, "DB3_RECORD_NOT_FOUND"),
            (.db3ClientOutdated, "DB3_CLIENT_OUTDATED"),
            (.db3SyncOff, "DB3_SYNC_OFF"),
            (.db3Deleted, "DB3_DELETED"),
            (.db3TriggerRefused, "DB3_TRIGGER_REFUSED"),
            (.db3DeclarationRefusedTyped, "DB3_DECLARATION_REFUSED_TYPED"),
            (.db3ModelNotDeclared, "DB3_MODEL_NOT_DECLARED"),
            (.db3LocalOnly, "DB3_LOCAL_ONLY"),
            (.db3IndexInvalid, "DB3_INDEX_INVALID"),
            (.db3IndexSetField, "DB3_INDEX_SET_FIELD"),
            (.db3IndexNotSetField, "DB3_INDEX_NOT_SET_FIELD"),
            (.db3IndexNameTaken, "DB3_INDEX_NAME_TAKEN"),
            (.db3IndexExists, "DB3_INDEX_EXISTS"),
            (.db3IndexNotUnique, "DB3_INDEX_NOT_UNIQUE"),
            (.db3IndexNotFound, "DB3_INDEX_NOT_FOUND"),
            (.db3IndexInUse, "DB3_INDEX_IN_USE"),
            (.db3IndexPlacementUnsupported, "DB3_INDEX_PLACEMENT_UNSUPPORTED"),
            (.db3VectorInvalid, "DB3_VECTOR_INVALID"),
            (.db3ValueNotInEnum, "DB3_VALUE_NOT_IN_ENUM"),
            (.db3TypeNotAppendOnly, "DB3_TYPE_NOT_APPEND_ONLY"),
            (.db3TypeFieldRemovalNotEnabled, "DB3_TYPE_FIELD_REMOVAL_NOT_ENABLED"),
            (.db3TypeArchived, "DB3_TYPE_ARCHIVED"),
            (.db3CreateRoleRequired, "DB3_CREATE_ROLE_REQUIRED"),
            (.db3TypeUnknownToClient, "DB3_TYPE_UNKNOWN_TO_CLIENT"),
            (.db3TypeRefused, "DB3_TYPE_REFUSED"),
            (.db3DriftExceeded, "DB3_DRIFT_EXCEEDED"),
            (.queryIndexNotOnDevice, "QUERY_INDEX_NOT_ON_DEVICE"),
            (.queryIndexNotOnServer, "QUERY_INDEX_NOT_ON_SERVER"),
            (.db3IndexDeclinedOnDevice, "DB3_INDEX_DECLINED_ON_DEVICE"),
            (.db3IndexCannotServe, "DB3_INDEX_CANNOT_SERVE"),
            (.db3IndexModelExists, "DB3_INDEX_MODEL_EXISTS"),
            (.db3IndexGenerationStale, "DB3_INDEX_GENERATION_STALE"),
            (.db3IndexModelStale, "DB3_INDEX_MODEL_STALE"),
            (.db3IndexModelNotFound, "DB3_INDEX_MODEL_NOT_FOUND"),
            (.db3IndexModelTooLarge, "DB3_INDEX_MODEL_TOO_LARGE"),
            (.db3IndexModelInvalid, "DB3_INDEX_MODEL_INVALID"),
            (.blobReadIdentityChanged, "BLOB_READ_IDENTITY_CHANGED"),
    ]

    func testJsBaoErrorCodeKeepsEveryFormerCodeAndAddsTheGeoCodes() {
        XCTAssertEqual(Self.formerCodes.count, 90)
        for (code, raw) in Self.formerCodes {
            XCTAssertEqual(code.rawValue, raw)
            XCTAssertEqual(JsBaoErrorCode(rawValue: raw), code)
        }
        XCTAssertEqual(Set(Self.formerCodes.map(\.0)).count, 90, "every former code is distinct")
        XCTAssertEqual(JsBaoErrorCode.db3GeoInvalid.rawValue, "DB3_GEO_INVALID")
        XCTAssertEqual(JsBaoErrorCode.queryGeoBudgetExceeded.rawValue, "QUERY_GEO_BUDGET_EXCEEDED")
        XCTAssertEqual(JsBaoErrorCode.geoFieldDb3Only.rawValue, "GEO_FIELD_DB3_ONLY")
    }

    func testAnUnknownCodeIsCarriedAsItself() {
        let code = JsBaoErrorCode(rawValue: "SOMETHING_NEW")
        XCTAssertEqual(code.rawValue, "SOMETHING_NEW")
        XCTAssertEqual(code, JsBaoErrorCode(rawValue: "SOMETHING_NEW"))
        XCTAssertNotEqual(code, .documentConstraintViolated)
        XCTAssertEqual(Set([code, JsBaoErrorCode(rawValue: "SOMETHING_NEW"), .offline]).count, 2)
        let error = JsBaoError(code: code)
        XCTAssertEqual(error.message, "SOMETHING_NEW")
        XCTAssertEqual(JsBaoError(code: .db3GeoInvalid).message, "DB3_GEO_INVALID")
    }

    // MARK: - Edge: an app-built loader error

    func testALoaderErrorBuiltFromItsRawValueEqualsTheLoadersAndPrintsItsRawValue() {
        let built = TomlSchemaLoaderError(rawValue: "unknownFieldType")
        XCTAssertEqual(String(describing: built), "unknownFieldType")
        XCTAssertThrowsError(try TomlSchemaLoader.load(tomlString: "[models.Bad.fields.thing]\ntype = \"mystery\"\n")) { error in
            XCTAssertEqual(error as? TomlSchemaLoaderError, built)
            XCTAssertEqual(error as? TomlSchemaLoaderError, .unknownFieldType)
        }
    }
}
