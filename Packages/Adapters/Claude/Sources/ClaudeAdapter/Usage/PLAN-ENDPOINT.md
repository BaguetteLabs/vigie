# Claude plan-usage endpoint (Story 7.3)

Unofficial, undocumented, and the only remote call the Claude adapter makes. Every assumption below is coded in
`ClaudePlanUsageClient.swift` (request, status mapping, decode) and `ClaudeCodeCredential.swift` (stored login).
When it breaks, patch those two files and the fixtures in `Tests/PlanUsageFixtures/`; nothing outside this
package knows the shape.

## Request

```
GET https://api.anthropic.com/api/oauth/usage
Authorization: Bearer <access token>
anthropic-beta: oauth-2025-04-20
Accept: application/json
```

Sent through `AdapterContext.http` only (AD-16). Timeout 15 s. Refreshed every 5 minutes and when the expanded
view opens (with a token already held in memory only, see Credential), only while `[modules."agents.sessions".adapter.claude] usage_providers` contains `"plan"`.

## Response (200)

```json
{
  "five_hour":        { "utilization": 37.0, "resets_at": "2026-11-08T15:00:00.123456+00:00" },
  "seven_day":        { "utilization": 12.0, "resets_at": "2026-11-12T08:00:00+00:00" },
  "seven_day_opus":   null,
  "seven_day_sonnet": { "utilization": 4.0, "resets_at": null },
  "extra_usage":      { "is_enabled": false, "monthly_limit": null, "used_credits": null, "utilization": null }
}
```

Treated as untrusted:

- An entry is a window only if it is an object with a numeric `utilization` (0–100, percent used) **and** a
  `resets_at` key. `resets_at` is ISO-8601 (fractional seconds of any length) or `null` (window not started:
  kept, no reset time). An unparseable `resets_at` skips the window.
- `five_hour` → `5h`, `seven_day` → `weekly`; any other window is kept under its key (`seven_day_opus`, …).
- `null` entries and objects without both fields (`extra_usage`) are ignored.
- A 200 body that is not a JSON object, or holds no window → `PlanUsageError.formatChanged`.

Windows become `UsageWindow(name:, used: utilization, limit: nil, resetsAt:)` (limit nil = `used` is a percent).

## Errors

| Case | `PlanUsageError` |
|---|---|
| transport failure | `.unavailable(status: nil)` |
| 401, 403 | `.unauthorized` |
| other non-200 | `.unavailable(status:)` |
| bad JSON / no window | `.formatChanged` |

`agents.usage` keeps the last good windows (`STALE · HH:MM`), raises one `setup.problem` "Claude plan usage
unavailable" (dedupe `plan:claude`), and resolves it on the next success.

## Credential

`plan_auth` (local.toml):

- `token`: the user pastes a token; stored by SecretStore as `adapter.claude/plan_token` (data-protection
  keychain, never synced). Missing → `.credentialMissing`.
- `claude_code`: Claude Code's stored login, read with `SecretStore.readExternal(ClaudeCodeCredential.descriptor)`
  only after the user clicked Allow, and then only on a user action (consent in `local.toml` `[consents."claude.claude_code_login"] granted_at`).
  - Login keychain, generic password, service `Claude Code-credentials`, account = macOS user name (no account
    hint: the first item of the service is read).
  - Value: JSON `{"claudeAiOauth": {"accessToken", "refreshToken", "expiresAt" (ms since 1970), "scopes",
    "subscriptionType"}}`. Only `accessToken` and `expiresAt` are read.
  - `expiresAt` at or before now → `.credentialExpired`. Vigie **never** uses the refresh token, never writes
    or renews the item: the user signs in to Claude Code again (Claude Code renews it itself when it runs).
  - No consent → `.consentRequired`; item missing or unreadable → `.credentialMissing`; Keychain prompt refused
    (`errSecUserCanceled`, `errSecAuthFailed`, `errSecInteractionNotAllowed`) → `.credentialDenied`, and the
    background fetches throw `.credentialDenied` without reading for `ClaudePlanUsageProvider.denialBackoff`
    (1 hour); a manual Refresh still tries. Granting or revoking consent in Settings, or relaunching, clears it.

The pasted token is read from SecretStore at each fetch.

### Claude Code's login: the Keychain is read only on user action (2026-12-16, accepted by Romain)

`plan_auth = claude_code` combines two sources. Source order at each refresh:

1. **Status line capture** (`<statusline dir>/<account>.json`, written by `vigie statusline`): fresh (15 minutes
   or less, same Account) -> use it. No Keychain read, no network call, no consent needed.
2. **Held token**: a login already held in memory, consent still granted and not expired -> call the endpoint
   with it. No Keychain read.
3. **Nothing usable**: nothing is read in the background. The provider returns the last capture marked stale
   (its capture time is the age), or throws `.manualRefreshNeeded` (no alert; Settings says "Press Refresh to
   update"). `agents.usage` keeps its last values, stale with their age. A 401/403 in the background drops the
   held token and lands here.

The Keychain is read ONLY when the user acts: the Refresh control (Usage tab plan card, Settings › Usage) or the
Allow flow (`UsageFetchTrigger.user`). Never at launch, token expiry, view open, scheduled refresh or after a 401.
A user fetch follows 1 and 2 first, then reads once (concurrent ones share the read through
`ExternalCredentialCache.singleFlight`), holds `accessToken` and `expiresAt` (not the refresh token) in process
memory and calls the endpoint. It ignores any back-off: pressing Refresh is the user's decision.

Back-offs only change what background refreshes report (they never read anyway):

- A refused prompt (`errSecUserCanceled`, `errSecAuthFailed`, `errSecInteractionNotAllowed`) -> `.credentialDenied`
  for `denialBackoff` (1 hour); a failed read, malformed or expired login -> `failureBackoff` (1 hour) with its
  error; a token fresh from the Keychain that gets 401/403 -> `.unauthorized` for `failureBackoff`. Consent
  changes (`resetExternalCredential`) and relaunch clear them.
- A relaunch holds nothing: stage 3 until the user presses Refresh (or a capture arrives).
- Log line per read attempt, never a value: `claude login read: reason=<manual refresh|after 401|consent granted>
  outcome=<held|expired|denied(n)|missing|error|malformed> backoff=<set|none>`. Reads appear only right after a
  Refresh press or an Allow: `log show` with predicate `eventMessage CONTAINS "claude login read"`.
- Worst case reads: one per user press (before: up to one per 5 minute refresh).

`agents.usage` also polls `freshLocalSnapshot` every 30 s for `claude_code` (a fresh capture, free), so a running
Claude Code session updates the windows within 30 s without any request.

## Verified

- 2026-11-08: the Keychain item's attributes on the dev Mac (service and account only; the value was not read).
- The response shape is from community reports of Claude Code's `/usage`; not yet seen live by Vigie. First live
  check: Romain, with `plan` enabled in Settings › Usage.
