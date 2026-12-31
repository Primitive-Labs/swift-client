import Foundation

// MARK: - AuthAPI
//
// Typed `client.auth` namespace for the auth surface (issue #964):
// magic-link, OTP, auth-config, logout, identity accessors, the
// offline-grant suite, and passkeys (#929 — wire-level methods below; the
// native AuthenticationServices flows `registerPasskey` / `signInWithPasskey`
// live in `AuthAPI+NativePasskeys.swift`). Native Google sign-in (#928)
// lives on the client itself (`JsBaoClient.signInWithGoogle`,
// GoogleSignIn.swift), matching the JS client where sign-in entry points
// hang off the top-level client.
//
// Like `MeAPI` / `SessionAPI`, this is a thin facade that delegates to the
// internal `AuthController` via injected closures — it holds no auth state of
// its own. Closures keep `AuthController` out of the public API surface while
// letting `JsBaoClient` wire the real implementations.

public final class AuthAPI: @unchecked Sendable {
    // Identity / token accessors
    private let _getUserId: () -> String?
    private let _getToken: () -> String?
    private let _isAuthenticated: () -> Bool

    // Non-native sign-in flows.
    //
    // `_emailSignInRequest` (#2884) is the one email entry point; it is
    // optional only so an instance wired before the unified flow existed
    // still compiles (it throws when called unwired).
    private let _emailSignInRequest: ((_ email: String, _ redirectUri: String?) async throws -> Bool)?
    private let _magicLinkVerify: (_ token: String) async throws -> MagicLinkVerifyResult
    // Carries the optional #466 invite token through verify. When unwired,
    // `magicLinkVerify(token:inviteToken:)` falls back to the token-only path.
    private let _magicLinkVerifyWithInvite: ((_ token: String, _ inviteToken: String?) async throws -> MagicLinkVerifyResult)?
    private let _otpVerify: (_ email: String, _ code: String) async throws -> OtpVerifyResult
    // Carries the optional #466 invite token through verify. When unwired,
    // `otpVerify` falls back to the email+code-only path.
    private let _otpVerifyWithInvite: ((_ email: String, _ code: String, _ inviteToken: String?) async throws -> OtpVerifyResult)?

    // App auth config (`GET settings/sign-in`)
    private let _getAuthConfig: () async throws -> AuthConfigInfo
    // App-launch config subset. When unwired, derived from `_getAuthConfig`
    // by projecting the shared sign-in settings envelope.
    private let _getAppConfig: (() async throws -> AppConfigInfo)?

    // Logout. `_logout` is the legacy wipeLocal-only closure retained for the
    // existing `JsBaoClient` wiring; `_logoutWithOptions`, when wired, carries
    // the full `LogoutOptions` bag (revokeOffline / clearOfflineIdentity /
    // waitForDisconnect) through to the controller.
    private let _logout: (_ wipeLocal: Bool) async throws -> Void
    private let _logoutWithOptions: ((_ options: LogoutOptions) async throws -> Void)?

    // Offline-grant suite
    private let _enableOfflineAccess: (_ options: EnableOfflineAccessOptions) async throws -> EnableOfflineAccessResult
    private let _unlockOffline: () async throws -> Bool
    private let _getOfflineGrantStatus: () -> OfflineGrantStatus
    private let _renewOfflineGrant: (_ options: EnableOfflineAccessOptions) async throws -> Bool
    private let _revokeOfflineGrant: (_ options: RevokeOfflineGrantOptions) async throws -> Void
    private let _hasOfflineGrantStored: () -> Bool
    // The PIN-aware unlock. Separate from `_unlockOffline` because that
    // closure's type is part of this public initializer's signature; an
    // instance that did not wire this one throws rather than unlocking
    // without the PIN.
    private let _unlockOfflineWithPin: ((_ pinProvider: @escaping @Sendable () async -> String) async throws -> Bool)?

    // Passkeys (#929). Wire-level closures returning the typed DTOs;
    // `internal` (not `private`) so the AuthenticationServices-gated native
    // flows in `AuthAPI+NativePasskeys.swift` (a separate file) can reach
    // them. All optional for source compatibility — unwired instances throw.
    // The `credential` argument stays a `JSONValue` object: it is the
    // authenticator's response, whose shape belongs to WebAuthn rather than
    // to this SDK.
    // The rpId-aware start closures (#3024). Separate from the originals for
    // the same reason `magicLinkVerifyWithInvite` is separate from
    // `magicLinkVerify`: the existing closure types are part of this public
    // initializer's signature. `JsBaoClient` wires these; an instance that
    // wired only the legacy closure cannot carry an rpId, and asking for one
    // there throws rather than silently dropping it — dropping the requested
    // relying party is exactly the bug #3024 fixes.
    let _passkeyAuthStartWithRpId: ((_ rpId: String?) async throws -> PasskeyAuthStartResult)?
    let _passkeyRegisterStartWithRpId: ((_ rpId: String?) async throws -> PasskeyRegisterStartResult)?
    let _passkeyAuthStart: (() async throws -> PasskeyAuthStartResult)?
    let _passkeyAuthFinish: ((_ credential: JSONValue, _ challengeToken: String) async throws -> PasskeySignInResult)?
    let _passkeyRegisterStart: (() async throws -> PasskeyRegisterStartResult)?
    let _passkeyRegisterFinish: ((_ credential: JSONValue, _ challengeToken: String, _ deviceName: String?, _ inviteToken: String?) async throws -> PasskeyRegistrationResult)?
    let _passkeyList: (() async throws -> PasskeyListResult)?
    let _passkeyDelete: ((_ passkeyId: String) async throws -> PasskeyDeleteResult)?
    let _passkeyUpdate: ((_ passkeyId: String, _ deviceName: String) async throws -> PasskeyUpdateResult)?

    // The sign-in helpers. Optional for source compatibility: an unwired
    // request or callback throws, and an unwired target applies the rule with
    // no `oauthRedirectUri` and no `links.appBaseURL`.
    private let _emailSignInRequestWithTarget: ((_ email: String, _ target: EmailSignInTarget) async throws -> Bool)?
    private let _emailSignInLinkTarget: ((_ target: EmailSignInTarget) -> String?)?
    private let _handleSignInCallback: ((_ url: URL, _ inviteToken: String?) async throws -> SignInCallbackResult)?

    public init(
        getUserId: @escaping () -> String?,
        getToken: @escaping () -> String?,
        isAuthenticated: @escaping () -> Bool,
        emailSignInRequest: ((_ email: String, _ redirectUri: String?) async throws -> Bool)? = nil,
        magicLinkVerify: @escaping (_ token: String) async throws -> MagicLinkVerifyResult,
        magicLinkVerifyWithInvite: ((_ token: String, _ inviteToken: String?) async throws -> MagicLinkVerifyResult)? = nil,
        otpVerify: @escaping (_ email: String, _ code: String) async throws -> OtpVerifyResult,
        otpVerifyWithInvite: ((_ email: String, _ code: String, _ inviteToken: String?) async throws -> OtpVerifyResult)? = nil,
        getAuthConfig: @escaping () async throws -> AuthConfigInfo,
        getAppConfig: (() async throws -> AppConfigInfo)? = nil,
        logout: @escaping (_ wipeLocal: Bool) async throws -> Void,
        logoutWithOptions: ((_ options: LogoutOptions) async throws -> Void)? = nil,
        enableOfflineAccess: @escaping (_ options: EnableOfflineAccessOptions) async throws -> EnableOfflineAccessResult,
        unlockOffline: @escaping () async throws -> Bool,
        getOfflineGrantStatus: @escaping () -> OfflineGrantStatus,
        renewOfflineGrant: @escaping (_ options: EnableOfflineAccessOptions) async throws -> Bool,
        revokeOfflineGrant: @escaping (_ options: RevokeOfflineGrantOptions) async throws -> Void,
        hasOfflineGrantStored: @escaping () -> Bool,
        passkeyAuthStartWithRpId: ((_ rpId: String?) async throws -> PasskeyAuthStartResult)? = nil,
        passkeyRegisterStartWithRpId: ((_ rpId: String?) async throws -> PasskeyRegisterStartResult)? = nil,
        passkeyAuthStart: (() async throws -> PasskeyAuthStartResult)? = nil,
        passkeyAuthFinish: ((_ credential: JSONValue, _ challengeToken: String) async throws -> PasskeySignInResult)? = nil,
        passkeyRegisterStart: (() async throws -> PasskeyRegisterStartResult)? = nil,
        passkeyRegisterFinish: ((_ credential: JSONValue, _ challengeToken: String, _ deviceName: String?, _ inviteToken: String?) async throws -> PasskeyRegistrationResult)? = nil,
        passkeyList: (() async throws -> PasskeyListResult)? = nil,
        passkeyDelete: ((_ passkeyId: String) async throws -> PasskeyDeleteResult)? = nil,
        passkeyUpdate: ((_ passkeyId: String, _ deviceName: String) async throws -> PasskeyUpdateResult)? = nil,
        emailSignInRequestWithTarget: ((_ email: String, _ target: EmailSignInTarget) async throws -> Bool)? = nil,
        emailSignInLinkTarget: ((_ target: EmailSignInTarget) -> String?)? = nil,
        handleSignInCallback: ((_ url: URL, _ inviteToken: String?) async throws -> SignInCallbackResult)? = nil,
        unlockOfflineWithPin: ((_ pinProvider: @escaping @Sendable () async -> String) async throws -> Bool)? = nil
    ) {
        self._getUserId = getUserId
        self._getToken = getToken
        self._isAuthenticated = isAuthenticated
        self._emailSignInRequest = emailSignInRequest
        self._magicLinkVerify = magicLinkVerify
        self._magicLinkVerifyWithInvite = magicLinkVerifyWithInvite
        self._otpVerify = otpVerify
        self._otpVerifyWithInvite = otpVerifyWithInvite
        self._getAuthConfig = getAuthConfig
        self._getAppConfig = getAppConfig
        self._logout = logout
        self._logoutWithOptions = logoutWithOptions
        self._enableOfflineAccess = enableOfflineAccess
        self._unlockOffline = unlockOffline
        self._getOfflineGrantStatus = getOfflineGrantStatus
        self._renewOfflineGrant = renewOfflineGrant
        self._revokeOfflineGrant = revokeOfflineGrant
        self._hasOfflineGrantStored = hasOfflineGrantStored
        self._passkeyAuthStartWithRpId = passkeyAuthStartWithRpId
        self._passkeyRegisterStartWithRpId = passkeyRegisterStartWithRpId
        self._passkeyAuthStart = passkeyAuthStart
        self._passkeyAuthFinish = passkeyAuthFinish
        self._passkeyRegisterStart = passkeyRegisterStart
        self._passkeyRegisterFinish = passkeyRegisterFinish
        self._passkeyList = passkeyList
        self._passkeyDelete = passkeyDelete
        self._passkeyUpdate = passkeyUpdate
        self._emailSignInRequestWithTarget = emailSignInRequestWithTarget
        self._emailSignInLinkTarget = emailSignInLinkTarget
        self._handleSignInCallback = handleSignInCallback
        self._unlockOfflineWithPin = unlockOfflineWithPin
    }

    // MARK: - Identity / token accessors

    /// The current user's id, or `nil` when unauthenticated.
    public var userId: String? { _getUserId() }

    /// The current access token, or `nil` when unauthenticated.
    public var token: String? { _getToken() }

    /// Whether the client currently holds an authenticated session.
    /// Mirrors JS `client.isAuthenticated()`.
    /// - Stability: production
    public func isAuthenticated() -> Bool { _isAuthenticated() }

    /// Block until a user id is available (e.g. while a persisted session
    /// rehydrates or a refresh completes), or throw on timeout. Mirrors JS
    /// `client.waitForUserId({ timeoutMs })`. Returns immediately if a user id
    /// is already present.
    ///
    /// `timeout` is a `TimeInterval` in **seconds** (renamed from `timeoutMs`),
    /// and its default moved from 5s to **10s** in the same change
    /// so it agrees with the client-level wait it sits beside. JS still
    /// defaults to 5s.
    ///
    /// Implemented here by polling the injected `getUserId` accessor — the
    /// Swift `AuthController` exposes no event-driven waiter, so this matches
    /// the JS contract (resolve-with-id / throw-on-timeout) without one.
    /// - Stability: production
    @discardableResult
    public func waitForUserId(timeout: TimeInterval = 10) async throws -> String {
        if let uid = _getUserId() { return uid }

        let deadline = Date().addingTimeInterval(Swift.max(0, timeout))
        let pollIntervalNs: UInt64 = 50_000_000 // 50ms
        while Date() < deadline {
            if let uid = _getUserId() { return uid }
            try await Task.sleep(nanoseconds: pollIntervalNs)
        }
        if let uid = _getUserId() { return uid }
        throw AuthError(code: .unauthorized, message: "waitForUserId timeout")
    }

    // MARK: - Email sign-in (#2884)

    /// Request ONE sign-in email carrying both credentials — a 6-digit code
    /// and, when the app allow-lists the redirect target, a magic link. The
    /// user finishes by typing the code or tapping the link; nothing here
    /// picks a method. Mirrors JS
    /// `emailSignInRequest(email, { redirectUri })`.
    ///
    /// The link lands on `emailSignInLinkTarget(.uri(redirectUri))`: with no
    /// `redirectUri` (nil or empty), `options.auth.oauthRedirectUri`, else
    /// `links.appBaseURL`'s origin + `/oauth/callback`, else no link. Ask for
    /// a code-only email with `emailSignInRequest(email:target: .codeOnly)`.
    /// A target that is sent must match the app's non-empty
    /// `emailRedirectUris`, or the request is rejected 400
    /// `Invalid redirect URI`; the client does not retry without it.
    /// - Stability: production
    public func emailSignInRequest(
        _ params: EmailSignInRequestParams
    ) async throws -> EmailSignInRequestResult {
        guard let request = _emailSignInRequest else {
            throw JsBaoError(
                code: .unavailable,
                message: "emailSignInRequest is not wired on this AuthAPI instance"
            )
        }
        let success = try await request(params.email, params.redirectUri)
        return EmailSignInRequestResult(success: success)
    }

    /// Convenience overload taking the fields directly.
    /// - Stability: production
    public func emailSignInRequest(
        email: String,
        redirectUri: String? = nil
    ) async throws -> EmailSignInRequestResult {
        try await emailSignInRequest(
            EmailSignInRequestParams(email: email, redirectUri: redirectUri)
        )
    }

    /// Request one sign-in email whose link lands on `target`, or none for
    /// `.codeOnly`. Mirrors JS `emailSignInRequest(email, { redirectUri })`,
    /// where `redirectUri: null` is `.codeOnly`.
    /// - Stability: production
    public func emailSignInRequest(
        email: String,
        target: EmailSignInTarget
    ) async throws -> EmailSignInRequestResult {
        guard let request = _emailSignInRequestWithTarget else {
            throw JsBaoError(
                code: .unavailable,
                message: "emailSignInRequest(email:target:) is not wired on this AuthAPI instance"
            )
        }
        return EmailSignInRequestResult(success: try await request(email, target))
    }

    /// The target `emailSignInRequest(email:target:)` would ask the link to
    /// land on, or `nil` for a code-only email. Sends nothing. Mirrors JS
    /// `emailSignInLinkTarget(redirectUri)`. The first that applies:
    ///
    /// 1. `.uri` with a non-empty string, or `nil` for `.codeOnly`.
    /// 2. `options.auth.oauthRedirectUri`.
    /// 3. `links.appBaseURL`'s http(s) origin + `/oauth/callback`, read at
    ///    call time.
    /// 4. `nil`: a code-only email.
    /// - Stability: production
    public func emailSignInLinkTarget(_ target: EmailSignInTarget = .automatic) -> String? {
        if let linkTarget = _emailSignInLinkTarget { return linkTarget(target) }
        return SignInRules.emailSignInLinkTarget(target, oauthRedirectUri: nil, appBaseURL: nil)
    }

    /// Finish a sign-in from the URL an emailed link or an OAuth redirect
    /// opened: a `magic_token` is verified with `magicLinkVerify`, a `code` +
    /// `state` pair is exchanged with the OAuth callback. Returns once the
    /// client is signed in. Mirrors JS `handleSignInCallback(url, { inviteToken })`.
    ///
    /// Only this grammar is accepted; anything else throws `AuthError` with
    /// code `.invalidToken` and a message starting `Sign-in callback refused:`
    /// that names the failed rule, before any request is made:
    ///
    /// 1. A URL is given.
    /// 2. Its scheme is http(s), or the scheme of a non-http(s)
    ///    `options.auth.oauthRedirectUri`.
    /// 3. An http(s) URL is on `links.appBaseURL`'s origin.
    /// 4. Its path is `oauthRedirectUri`'s when it has the URL's kind, else
    ///    `/oauth/callback`, compared percent-encoded.
    /// 5. `magic_token`, `code` and `state` each appear at most once, never
    ///    empty.
    /// 6. Not both `magic_token` and `code`.
    /// 7. `code` comes with `state`.
    /// 8. It carries `magic_token`, or `code` with `state`.
    /// 9. A `state` decodes as base64 JSON to an object.
    ///
    /// A `state` beside `magic_token` is the app's own bag: its `continueUrl`
    /// is returned, and its `inviteToken` is used when `inviteToken` is nil. A
    /// failed verify or exchange throws that call's own error.
    /// - Stability: production
    public func handleSignInCallback(
        _ url: URL,
        inviteToken: String? = nil
    ) async throws -> SignInCallbackResult {
        guard let handle = _handleSignInCallback else {
            throw JsBaoError(
                code: .unavailable,
                message: "handleSignInCallback is not wired on this AuthAPI instance"
            )
        }
        return try await handle(url, inviteToken)
    }

    // MARK: - Magic link

    /// Verify a magic-link token, completing sign-in. On success the SDK has
    /// already applied the returned access token. Mirrors JS
    /// `auth.magicLinkVerify(token, { inviteToken })`.
    ///
    /// `inviteToken`: when present, accepts the named invitation
    /// server-side during verify and resolves deferred grants to the
    /// signing-in user — even when the magic-link email differs from the
    /// invited email. Threaded through only when the invite-aware closure is
    /// wired; otherwise the token-only path is used.
    /// - Stability: production
    public func magicLinkVerify(token: String, inviteToken: String? = nil) async throws -> MagicLinkVerifyResult {
        if let verifyWithInvite = _magicLinkVerifyWithInvite {
            return try await verifyWithInvite(token, inviteToken)
        }
        return try await _magicLinkVerify(token)
    }

    // MARK: - OTP

    /// Verify an OTP code, completing sign-in. On success the SDK has already
    /// applied the returned access token. Mirrors JS
    /// `auth.otpVerify(email, code, { inviteToken })`.
    ///
    /// `inviteToken`: when present, accepts the named invitation
    /// server-side during verify and resolves deferred grants to the
    /// signing-in user — even when the signup email differs from the invited
    /// email. Threaded through only when the invite-aware closure is wired;
    /// otherwise the email+code-only path is used.
    /// - Stability: production
    public func otpVerify(_ params: OtpVerifyParams) async throws -> OtpVerifyResult {
        if let verifyWithInvite = _otpVerifyWithInvite {
            return try await verifyWithInvite(params.email, params.code, params.inviteToken)
        }
        return try await _otpVerify(params.email, params.code)
    }

    /// Convenience overload taking the fields directly.
    /// - Stability: production
    public func otpVerify(email: String, code: String, inviteToken: String? = nil) async throws -> OtpVerifyResult {
        try await otpVerify(OtpVerifyParams(email: email, code: code, inviteToken: inviteToken))
    }

    // MARK: - Auth config

    /// Fetch the app's auth configuration (`GET settings/sign-in`). Mirrors JS
    /// `auth.getAuthConfig()`, returning the typed `AuthConfigInfo`.
    /// - Stability: production
    public func getAuthConfig() async throws -> AuthConfigInfo {
        try await _getAuthConfig()
    }

    /// Fetch the app-launch config subset (`appId`, `name`, `mode`,
    /// `waitlistEnabled`, `googleAvailable`, `hasPasskey`, `emailSignInEnabled`).
    /// Mirrors JS `client.getAppConfig()` — the 7-field projection of the
    /// sign-in settings envelope used to decide what login UI to show before a
    /// session exists. Decodes the same `GET settings/sign-in` payload as
    /// `getAuthConfig()`; the extra fields are simply ignored.
    /// - Stability: production
    public func getAppConfig() async throws -> AppConfigInfo {
        if let getAppConfig = _getAppConfig {
            return try await getAppConfig()
        }
        // Unwired: project the 7 launch-UI fields out of the full
        // sign-in settings envelope (the same payload, extra fields ignored).
        // Projected by `AppConfigInfo`'s own initializer, not restated here:
        // the launch UI and the flow must not be able to disagree about
        // whether Google sign-in is available (#2891).
        return AppConfigInfo(from: try await _getAuthConfig())
    }

    // MARK: - Logout

    /// Sign out the current user. Mirrors JS `auth.logout(options)`. When the
    /// full-options closure is wired, the Swift `AuthController` honors
    /// `revokeOffline`, `wipeLocal`, `clearOfflineIdentity`, and
    /// `waitForDisconnect`; otherwise it falls back to the legacy
    /// `wipeLocal`-only path.
    /// - Stability: production
    public func logout(options: LogoutOptions = LogoutOptions()) async throws {
        if let logoutWithOptions = _logoutWithOptions {
            try await logoutWithOptions(options)
        } else {
            try await _logout(options.wipeLocal)
        }
    }

    // MARK: - Offline-grant suite

    /// Enable offline access by requesting a grant and storing it. Mirrors JS
    /// `auth.enableOfflineAccess(options)`, returning the typed
    /// `EnableOfflineAccessResult`.
    /// - Stability: production
    public func enableOfflineAccess(
        options: EnableOfflineAccessOptions = EnableOfflineAccessOptions()
    ) async throws -> EnableOfflineAccessResult {
        try await _enableOfflineAccess(options)
    }

    /// Unlock a stored offline grant (triggers Face ID / Touch ID when the
    /// grant is biometric-protected). Mirrors JS `auth.unlockOffline()`.
    /// Returns whether the unlock succeeded.
    /// - Stability: production
    @discardableResult
    public func unlockOffline() async throws -> Bool {
        try await _unlockOffline()
    }

    /// Unlock a stored offline grant, asking `pinProvider` for the user's PIN
    /// when the grant is PIN-protected (enabled with `allowPinFallback`).
    /// Mirrors JS `auth.unlockOffline(pinProvider)`. A wrong or empty PIN
    /// returns `false` with an `OfflineAuthFailedEvent` of reason
    /// `"pin_incorrect"` and leaves the grant stored.
    /// - Stability: production
    @discardableResult
    public func unlockOffline(pinProvider: @escaping @Sendable () async -> String) async throws -> Bool {
        guard let unlock = _unlockOfflineWithPin else {
            throw JsBaoError(
                code: .unavailable,
                message: "unlockOffline(pinProvider:) is not wired on this AuthAPI instance"
            )
        }
        return try await unlock(pinProvider)
    }

    /// The status of the offline grant stored for the signed-in user, online
    /// or offline, with no Face ID / Touch ID or PIN prompt. `available` is
    /// `false` when no user is signed in or their grant is missing or past its
    /// expiry. Known once `client.waitForStorageReady()` returns. Mirrors JS
    /// `auth.getOfflineGrantStatus()`.
    public var offlineGrantStatus: OfflineGrantStatus {
        _getOfflineGrantStatus()
    }

    /// Renew the offline grant while online, never with less protection than
    /// the stored grant has. Mirrors JS `auth.renewOfflineGrantOnline(...)`.
    /// Returns whether renewal succeeded; `false` leaves the stored grant as
    /// it was.
    /// - Stability: production
    @discardableResult
    public func renewOfflineGrant(
        options: EnableOfflineAccessOptions = EnableOfflineAccessOptions()
    ) async throws -> Bool {
        try await _renewOfflineGrant(options)
    }

    /// Revoke the stored offline grant, as `client.revokeOfflineGrant(options:)`
    /// does, its `wipeLocal` included. Mirrors JS `auth.revokeOfflineGrant(options)`.
    /// - Stability: production
    public func revokeOfflineGrant(
        options: RevokeOfflineGrantOptions = RevokeOfflineGrantOptions()
    ) async throws {
        try await _revokeOfflineGrant(options)
    }

    /// Whether an offline grant is stored on this device, whoever's it is and
    /// also after a sign-out that kept it. For a grant the signed-in user can
    /// use, read `offlineGrantStatus`. Mirrors JS `auth.hasOfflineGrantStored()`.
    /// - Stability: production
    public func hasOfflineGrantStored() -> Bool {
        _hasOfflineGrantStored()
    }

    // MARK: - Passkeys (#929) — wire-level methods
    //
    // These mirror the JS client one-to-one (`passkeyAuthStart`,
    // `passkeyAuthFinish`, `passkeyRegisterStart`, `passkeyRegisterFinish`,
    // `passkeyList`, `passkeyDelete`, `passkeyUpdate`). Most apps should use
    // the native conveniences `signInWithPasskey(...)` /
    // `registerPasskey(...)` (see `AuthAPI+NativePasskeys.swift`), which
    // drive the system passkey sheet and call these under the hood.

    /// Start the passkey sign-in flow. Mirrors JS `passkeyAuthStart()`:
    /// returns the WebAuthn request options (challenge is base64url) plus a
    /// short-lived `challengeToken` to pass back to `passkeyAuthFinish`.
    ///
    /// `rpId` names the relying party the ceremony runs against — pass the
    /// host in the app's `webcredentials:` entitlement. Defaults to
    /// `AuthConfig.passkeyRpId`; with neither, the server picks from the
    /// request's `Origin`, which a native client never sends.
    /// - Stability: production
    public func passkeyAuthStart(
        rpId: String? = nil
    ) async throws -> PasskeyAuthStartResult {
        if let passkeyAuthStartWithRpId = _passkeyAuthStartWithRpId {
            return try await passkeyAuthStartWithRpId(rpId)
        }
        guard let passkeyAuthStart = _passkeyAuthStart, rpId == nil else {
            throw JsBaoError(code: .unavailable, message: "Passkey API not wired")
        }
        return try await passkeyAuthStart()
    }

    /// Complete passkey sign-in with an authenticator's
    /// `AuthenticationResponseJSON` (all binary fields base64url). Mirrors JS
    /// `passkeyAuthFinish(credential, challengeToken)`. On success the SDK
    /// has already applied the returned access token (cause `"passkeyAuth"`).
    /// - Stability: production
    public func passkeyAuthFinish(
        credential: [String: Any],
        challengeToken: String
    ) async throws -> PasskeySignInResult {
        try await passkeyAuthFinish(
            credential: try JSONCoding.decode(JSONValue.self, from: credential),
            challengeToken: challengeToken
        )
    }

    /// `passkeyAuthFinish` taking the credential as an already-typed
    /// `JSONValue` — what the native flow builds.
    func passkeyAuthFinish(
        credential: JSONValue,
        challengeToken: String
    ) async throws -> PasskeySignInResult {
        guard let passkeyAuthFinish = _passkeyAuthFinish else {
            throw JsBaoError(code: .unavailable, message: "Passkey API not wired")
        }
        return try await passkeyAuthFinish(credential, challengeToken)
    }

    /// Start registering a passkey for the **current (authenticated) user**.
    /// Mirrors JS `passkeyRegisterStart()`: returns the WebAuthn creation
    /// options (challenge and `user.id` are base64url) plus a short-lived
    /// `challengeToken` to pass back to `passkeyRegisterFinish`.
    ///
    /// `rpId` names the relying party to register the passkey under, exactly
    /// as in `passkeyAuthStart(rpId:)`.
    /// - Stability: production
    public func passkeyRegisterStart(
        rpId: String? = nil
    ) async throws -> PasskeyRegisterStartResult {
        if let passkeyRegisterStartWithRpId = _passkeyRegisterStartWithRpId {
            return try await passkeyRegisterStartWithRpId(rpId)
        }
        guard let passkeyRegisterStart = _passkeyRegisterStart, rpId == nil else {
            throw JsBaoError(code: .unavailable, message: "Passkey API not wired")
        }
        return try await passkeyRegisterStart()
    }

    /// Complete passkey registration with an authenticator's
    /// `RegistrationResponseJSON`. Mirrors JS
    /// `passkeyRegisterFinish({ credential, challengeToken, deviceName,
    /// inviteToken })`.
    /// - Stability: production
    public func passkeyRegisterFinish(
        credential: [String: Any],
        challengeToken: String,
        deviceName: String? = nil,
        inviteToken: String? = nil
    ) async throws -> PasskeyRegistrationResult {
        try await passkeyRegisterFinish(
            credential: try JSONCoding.decode(JSONValue.self, from: credential),
            challengeToken: challengeToken,
            deviceName: deviceName,
            inviteToken: inviteToken
        )
    }

    /// `passkeyRegisterFinish` taking the credential as an already-typed
    /// `JSONValue` — what the native flow builds.
    func passkeyRegisterFinish(
        credential: JSONValue,
        challengeToken: String,
        deviceName: String?,
        inviteToken: String?
    ) async throws -> PasskeyRegistrationResult {
        guard let passkeyRegisterFinish = _passkeyRegisterFinish else {
            throw JsBaoError(code: .unavailable, message: "Passkey API not wired")
        }
        return try await passkeyRegisterFinish(credential, challengeToken, deviceName, inviteToken)
    }

    /// List the current user's registered passkeys. Mirrors JS
    /// `passkeyList()`.
    /// - Stability: production
    public func passkeyList() async throws -> PasskeyListResult {
        guard let passkeyList = _passkeyList else {
            throw JsBaoError(code: .unavailable, message: "Passkey API not wired")
        }
        return try await passkeyList()
    }

    /// Delete a registered passkey by id. Mirrors JS
    /// `passkeyDelete(passkeyId)`.
    /// - Stability: production
    @discardableResult
    public func passkeyDelete(passkeyId: String) async throws -> PasskeyDeleteResult {
        guard let passkeyDelete = _passkeyDelete else {
            throw JsBaoError(code: .unavailable, message: "Passkey API not wired")
        }
        return try await passkeyDelete(passkeyId)
    }

    /// Rename a registered passkey. Mirrors JS
    /// `passkeyUpdate(passkeyId, { deviceName })`.
    /// - Stability: production
    @discardableResult
    public func passkeyUpdate(passkeyId: String, deviceName: String) async throws -> PasskeyUpdateResult {
        guard let passkeyUpdate = _passkeyUpdate else {
            throw JsBaoError(code: .unavailable, message: "Passkey API not wired")
        }
        return try await passkeyUpdate(passkeyId, deviceName)
    }
}

// MARK: - PasskeyWire bridging
//
// `PasskeyWire` speaks the WebAuthn `[String: Any]` dictionaries that
// AuthenticationServices and @simplewebauthn exchange. The typed passkey
// results carry the options as a `JSONValue`, so the native flows convert
// once, here, rather than each call site re-deriving the bridge.

extension PasskeyAuthStartResult {
    /// The WebAuthn request options as the dictionary `PasskeyWire` parses.
    var wireOptions: [String: Any] {
        get throws { try JSONCoding.jsonObject(from: options) as? [String: Any] ?? [:] }
    }
}

extension PasskeyRegisterStartResult {
    /// The WebAuthn creation options as the dictionary `PasskeyWire` parses.
    var wireOptions: [String: Any] {
        get throws { try JSONCoding.jsonObject(from: options) as? [String: Any] ?? [:] }
    }
}
