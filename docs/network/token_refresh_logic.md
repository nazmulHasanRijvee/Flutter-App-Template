# Token Refresh & Rotation Architecture

This document details how [TokenRefreshInterceptor](../../lib/src/data/services/network/interceptors/token_refresh_interceptor.dart), [AccessTokenInterceptor](../../lib/src/data/services/network/interceptors/access_token_interceptor.dart), and [TokenManager](../../lib/src/data/services/network/auth/token_manager.dart) interact to achieve token attachment, single-flight token refreshing, optional token rotation, and reactive logout via `go_router`.

---

## 1. High-Level Architecture & Responsibilities

```text
 ┌───────────────────────────┐         ┌───────────────────────────┐
 │  AccessTokenInterceptor   │         │  TokenRefreshInterceptor  │
 │  Attaches Bearer Token    │         │  • Catches eligible 401s  │
 │                           │         │  • Single-flight Future   │
 │                           │         │  • Isolated _refreshDio   │
 │                           │         │  • Retries via app Dio    │
 └─────────────┬─────────────┘         └───────┬───────────┬───────┘
               │                               │           │
               │ reads token     saves/clears  │           │ GET /auth/refresh_token/
               ▼                 tokens        ▼           ▼
 ┌───────────────────────────────────────────────┐   ┌───────────────────────┐
 │                 TokenManager                  │   │     Backend API       │
 │  • Single Source of Truth (Memory + Storage)  │   │  /auth/refresh_token/ │
 │  • _sessionEpoch (guards stale refreshes)     │   └───────────────────────┘
 │  • sessionStream.distinct() (reactive auth)   │
 └─────────────┬─────────────────────────┬───────┘
               │ persists                │ emits false on clearSession()
               ▼                         ▼
 ┌───────────────────────────┐   ┌──────────────────────────────────────────┐
 │     SecureTokenStore      │   │  RouterRepositoryImpl -> go_router       │
 │     Encrypted Storage     │   │  (sessionStatus -> routerState -> /login)│
 └───────────────────────────┘   └──────────────────────────────────────────┘
```

| Component | Responsibility |
| :--- | :--- |
| **`AccessTokenInterceptor`** | Injects `Authorization: Bearer <accessToken>` into every outgoing request. |
| **`TokenRefreshInterceptor`** | Intercepts eligible `401` responses, deduplicates concurrent refreshes with a shared `_refreshFuture`, calls `GET` `Endpoints.refreshToken` using an isolated `_refreshDio` (disposed via `ref.onDispose` in [dio_client.dart](../../lib/src/data/services/network/dio_client.dart)), saves tokens through `TokenManager`, and retries the original request. |
| **`TokenManager`** | Single source of truth for token storage (in-memory + `TokenStore`). Contains no refresh HTTP logic. Tracks `_sessionEpoch` to prevent stale refreshes from overwriting or wiping a newer session, and emits session transitions on `sessionStream`. |
| **`go_router` pipeline** | Reacts to `sessionStream` (`RouterRepositoryImpl` → `sessionStatusProvider` → `routerStateProvider` → `RedirectGate`) and redirects to `/login` when the session is cleared. |

---

## 2. End-to-End Workflow Diagram

```text
┌─────────────────────────────────────────────────────────────────────────────────────────────────────────────┐
│ 1. API REQUEST FAILS                                                                                        │
│                                                                                                             │
│  ┌─────────────────────────┐     GET /user/profile      ┌─────────────────────────┐                         │
│  │     Dio HTTP Client     │ ─────────────────────────► │       Backend API       │                         │
│  │ (AccessTokenInterceptor)│ ◄───────────────────────── │  401 Token Expired      │                         │
│  └────────────┬────────────┘                            └─────────────────────────┘                         │
│               │                                                                                             │
│               ▼ passes 401 error                                                                            │
│  ┌─────────────────────────┐                                                                                │
│  │ TokenRefreshInterceptor │ ───► _shouldRefresh(): 401, not retried, has Authorization, != refreshEndpoint │
│  └────────────┬────────────┘                                                                                │
└───────────────┼─────────────────────────────────────────────────────────────────────────────────────────────┘
                │
                ▼
┌─────────────────────────────────────────────────────────────────────────────────────────────────────────────┐
│ 2. SINGLE-FLIGHT REFRESH & TOKEN ROTATION                                                                   │
│                                                                                                             │
│               ┌────────────────────────────────────────────┐                                                │
│               │          TokenRefreshInterceptor           │                                                │
│               │  _refreshFuture ??= _refreshAccessToken()  │                                                │
│               └───────────────────┬────────────────────────┘                                                │
│                                   │                                                                         │
│         ┌─────────────────────────┴────────────────────────┐                                                │
│         │ If refresh already running                       │ If first request (starts refresh)              │
│         ▼                                                  ▼                                                │
│  ┌─────────────────────────┐                    ┌─────────────────────────┐                                 │
│  │  Await _refreshFuture   │                    │   Stale-token check     │ (reuse new token if already     │
│  │  (No duplicate HTTP)    │                    │   GET refreshEndpoint   │  refreshed by another request)  │
│  └────────────┬────────────┘                    │   via _refreshDio       │                                 │
│               │                                 └────────────┬────────────┘                                 │
│               │                                              │                                              │
│               │                                              ▼ 200 OK {accessToken, refreshToken?}          │
│               │                                 ┌─────────────────────────┐                                 │
│               │                                 │ tokenManager.saveTokens │                                 │
│               │                                 │ (checks expectedEpoch)  │                                 │
│               │                                 └────────────┬────────────┘                                 │
│               │                                              │                                              │
│               └──────────────────────┬───────────────────────┘                                              │
│                                      │                                                                      │
│                                      ▼ completes (whenComplete resets _refreshFuture = null)                │
└──────────────────────────────────────┼──────────────────────────────────────────────────────────────────────┘
                                       │
                   ┌───────────────────┴───────────────────┐
                   │ newToken != null                      │ newToken == null
                   ▼                                       ▼
┌─────────────────────────────────────────┐   ┌───────────────────────────────────────────────────────────────┐
│ 3a. RETRY FAILED REQUEST (IN PARALLEL)  │   │ 3b. REFRESH FAILED                                            │
│                                         │   │                                                               │
│  _retry():                              │   │  • 401/403 or missing/empty refreshToken:                     │
│  • sets Authorization: Bearer <new>     │   │      _clearSessionIfCurrent(epoch) -> sessionStream(false)    │
│  • sets extra['auth_retry'] = true      │   │      -> go_router redirects to /login                         │
│  • calls dio.fetch(options)             │   │  • Offline / timeout / 5xx / invalid payload:                 │
│                                         │   │      session stays intact                                     │
│  Success -> handler.resolve(response)   │   │  • Always calls handler.next(err) (original 401)              │
│  Retry error -> handler.next(retryErr)  │   └───────────────────────────────────────────────────────────────┘
└─────────────────────────────────────────┘
```

---

## 3. Detailed Sequence Diagram

```mermaid
sequenceDiagram
    autonumber
    actor Caller as UI / Repository
    participant Dio as App Dio
    participant ATI as AccessTokenInterceptor
    participant TRI as TokenRefreshInterceptor
    participant TM as TokenManager
    participant Store as SecureTokenStore
    participant API as Backend Server

    Caller->>Dio: getUserProfile()
    Dio->>ATI: onRequest()
    ATI->>TM: get accessToken
    TM-->>ATI: "old_access_token"
    ATI->>API: GET /user/profile (Bearer old_access_token)
    API-->>Dio: 401 Unauthorized (Token Expired)

    Dio->>TRI: onError(DioException 401)
    Note over TRI: _shouldRefresh(err) == true

    critical Single-Flight Token Refresh (_refreshFuture)
        TRI->>TM: read accessToken (stale-token check)
        TRI->>TM: read sessionEpoch & refreshToken
        TRI->>API: _refreshDio.get('/auth/refresh_token/', Bearer refreshToken)
        API-->>TRI: 200 OK {accessToken: "new_at", refreshToken: "new_rt"}
        TRI->>TM: saveTokens(access: "new_at", refresh: "new_rt", expectedEpoch: epoch)
        TM->>Store: write(access, "new_at") & write(refresh, "new_rt")
        TM->>TM: Update in-memory _accessToken & _refreshToken
        TM-->>TRI: true
        Note over TRI: whenComplete resets _refreshFuture = null
    end

    Note over TRI: Separate try/catch for retry
    TRI->>Dio: _retry() -> dio.fetch(options) (auth_retry = true)
    Dio->>ATI: onRequest()
    ATI->>TM: get accessToken
    TM-->>ATI: "new_at"
    ATI->>API: GET /user/profile (Bearer new_at)
    API-->>TRI: 200 OK (Profile Data)
    TRI-->>Caller: handler.resolve(response) -> 200 OK
```

---

## 4. Key Mechanisms Explained

### 1. Single-Flight Concurrency (`_refreshFuture`)
If 5 requests hit `401` simultaneously:
- The 1st request assigns `_refreshFuture = _refreshAccessToken(err).whenComplete(() => _refreshFuture = null)`.
- Requests 2 through 5 see `_refreshFuture != null` and await the exact same `Future`.
- As soon as the refresh HTTP call finishes, `_refreshFuture` is reset to `null` and all 5 requests **retry in parallel** from that single refresh roundtrip. There is no mutable queue or sequential retry loop.

### 2. Stale-Token Fast Path
If request A refreshed the token just before request B's `401` arrived:
- At the top of `_refreshAccessToken()`, `currentToken` is compared with the `Authorization` header that failed (`failedAuth`).
- If `currentToken` is non-empty and `failedAuth != 'Bearer $currentToken'`, request B skips the refresh endpoint and immediately returns `currentToken` to retry.

### 3. Token Rotation (Top-Level Payload)
- Reads `data['accessToken']` and optional `data['refreshToken']` directly from the top-level JSON map returned by `GET /auth/refresh_token/`.
- When a non-empty `refreshToken` is included, `TokenManager.saveTokens()` writes both tokens to `SecureTokenStore` and memory; otherwise the existing `refreshToken` is preserved.

### 4. Isolated `_refreshDio`
- `TokenRefreshInterceptor` uses its own `Dio` instance (`_refreshDio`, 15s connect/receive timeouts) with no interceptors, preventing recursive refresh loops.
- `dioProvider` in [dio_client.dart](../../lib/src/data/services/network/dio_client.dart) registers `ref.onDispose(refreshInterceptor.dispose)` to close its socket pool cleanly.

### 5. Eligibility & Retry Guard (`_shouldRefresh` / `'auth_retry'`)
- `_shouldRefresh()` only handles errors where:
  - `err.response?.statusCode == 401`
  - `options.extra['auth_retry'] != true`
  - `options.headers['Authorization'] != null` (skips unauthenticated calls like login)
  - `options.path != refreshEndpoint`
- `_retry()` sets `options.extra['auth_retry'] = true` so a `401` on the retried request never loops or wipes the session.

### 6. Refresh vs. Retry Error Separation
- `onError()` awaits `_getNewAccessToken(err)` outside the retry `try/catch`.
- If refresh succeeds and the retried request fails (e.g., `400`, `404`, `500`, timeout), the caller receives the real `retryError` via `handler.next(retryError)` and the session stays intact.

### 7. Definitive Session Invalidation & Epoch Guard
- Only definitive auth failures call `_clearSessionIfCurrent(epoch)`:
  - missing or empty `refreshToken`
  - `401` or `403` from the refresh endpoint
- Network errors, timeouts, `5xx` responses, and invalid/missing `accessToken` payloads return `null` and leave the session intact.
- `_sessionEpoch` guards both `saveTokens(..., expectedEpoch: epoch)` and `_clearSessionIfCurrent(epoch)` so a refresh started before logout cannot resurrect an old session or wipe a newer login.
- `TokenRefreshInterceptor` never navigates directly; `TokenManager.clearSession()` emits `false` on `sessionStream`, which flows through [router_repository_impl.dart](../../lib/src/data/repositories/router_repository_impl.dart) → [session_status_provider.dart](../../lib/src/presentation/core/application_state/session_status_provider/session_status_provider.dart) → [router_state_provider.dart](../../lib/src/presentation/core/router/router_state/router_state_provider.dart) → `GoRouter` ([redirect_gate.dart](../../lib/src/presentation/core/router/redirect_gate.dart)) to redirect to `/login`.
