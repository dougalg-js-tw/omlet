# Does self-hosted Omlet support SSO?

Primary-source research supporting the Jetstar corporate tooling/security questionnaire, and a verification pass over the SSO conclusion recorded in [`omlet-tooling-review.md`](./omlet-tooling-review.md) (Detail 11). All in-repo citations are `path:line` against this repository. All external sources were accessed on **10 August 2026** unless stated otherwise.

## 1. Question and short answer

**Question:** does the open-source, self-hosted Omlet web app (`webapp/`) support single sign-on?

> **Short answer: no — not in any sense a security questionnaire would recognise.** The self-hosted web app implements exactly three login providers — Google OAuth 2.0, GitHub OAuth 2.0, and an email magic link whose sender is an unimplemented stub — plus an ungated test-user bypass. There is **no SAML, no generic OIDC, no LDAP, no SCIM and no MFA** in the source, the dependencies, the configuration surface, the docs or the upstream issue tracker. The **prior conclusion is verified, not refuted.**
>
> **Two honest qualifications.** First, "no SSO" is not the same as "no federation": Google OAuth against a corporate Google Workspace tenant, or GitHub OAuth against a Jetstar GitHub org, *is* delegated authentication and *will* inherit that tenant's MFA — so if Jetstar's IdP is Google Workspace, the answer moves from "no" to "partial, via Google". Second, an unmerged upstream pull request (#7) adds a GitLab provider with a **configurable base URL**, which is the closest thing in flight to a pluggable OAuth2 provider and is a useful template if Jetstar decides to build a native provider.

The one substantive correction to the prior review is in [§5](#5-upstream-signals): PR #7 **did** receive a maintainer code review on 9 July 2026, so the provider-extension path is not wholly unattended. The prior review's characterisation of it as simply "open and unmerged" understates that.

## 2. What self-hosted Omlet actually does for auth

### The provider registry is a closed, hardcoded set of three

The complete set of authentication providers is a `Record` literal with three keys:

```ts
export const authProviders: Record<LoginProviderType, Provider> = {
    [LoginProviderType.Google]: { auth: authGoogleUser,  getAuthUrl: getGoogleAuthUrl },
    [LoginProviderType.Github]: { auth: authGithubUser,  getAuthUrl: getGithubAuthUrl },
    [LoginProviderType.Email]:  { auth: authEmailUser,   getAuthUrl: getEmailAuthUrl },
};
```
— `webapp/src/backend/service/auth/auth.ts:390-403`

`LoginProviderType` is a three-member TypeScript enum — `google`, `github`, `email` (`webapp/src/backend/service/auth/models.ts:5-9`) — and it is used as the `Record` key type, so the set is closed at compile time. It is also the Mongoose schema `enum` for the stored session provider (`webapp/src/backend/service/user/models.ts:122-125`), so adding a provider is a schema change as well as a code change. **There is no plugin, registry, or discovery mechanism through which a fourth provider could be configured at deploy time.**

The router derives its allowed values from that same object, so the URL space is closed too:

```ts
provider: joi.string().valid(...Object.keys(authProviders)),
```
— `webapp/src/backend/router/pages.ts:230` (and identically at `:261`)

### The flow, step by step

1. **Login page.** The frontend calls `GET /api/auth-providers`, which returns four booleans derived purely from whether credentials are configured (`webapp/src/backend/router/api.ts:254-268`). The page renders a GitHub button, a Google button, and conditionally an email link and a test-user link (`webapp/src/frontend/pages/auth/Auth.tsx:134,139,144,150-151`). The shape is fixed in `webapp/src/frontend/models/AuthProviders.ts:1-6` — `google`, `github`, `email`, `testUser`.
2. **Redirect to provider.** `GET /auth/:provider` builds the provider authorisation URL and redirects (`pages.ts:226-255`). Google's URL is built by `google-auth-library` with scopes `userinfo.profile` and `userinfo.email` (`auth.ts:231-239`); GitHub's is built by hand against the hardcoded `https://github.com/login/oauth/authorize` with scope `read:user user:email` (`auth.ts:305-308`). CSRF/`state` carries only `{ isCli, clientId, redirect }`, base64-encoded, **unsigned** (`pages.ts:34-42`).
3. **Callback.** `GET /auth/:provider/login` exchanges the code (`pages.ts:257-336`). Google: `oAuth2Client.getToken()` then the ID token is **`jwt.decode`d, not signature-verified** (`auth.ts:256-258, 273-280`). GitHub: token exchange via `@octokit/auth-oauth-user`, then `GET /user` and `GET /user/emails` (`auth.ts:320-333`).
4. **Just-in-time user provisioning.** `authenticateUser` looks up by `(provider, externalId)`, then falls back to email, then **creates the user if neither matches** (`auth.ts:183-197`). Account linking on email match is automatic and unconditional (`auth.ts:191`). Workspace membership is then granted by consuming any matching invite, and **failure to find an invite is silently swallowed** (`auth.ts:199-203`) — so a successful login always yields an account, with or without workspace access.
5. **Session issue.** A `usersessions` document is created and its `_id` becomes the JWT `jti`; the JWT carries `{ userId, email, isAdmin, loginProvider }`, RS256-signed (`auth.ts:100-113, 88-98`). Expiry is `30d` for browser sessions and `365d` for CLI sessions (`webapp/src/config/backend.ts:54-55`).
6. **Session transport.** The token is set as an `httpOnly` cookie named `omlet-auth-token` with `maxAge` and `secure` and **no `SameSite`** (`pages.ts:209-217`, cookie name at `backend.ts:59`).
7. **Session verification.** Every request's identity comes from that cookie and nothing else (below). Verification is signature + algorithm only — `express-jwt` is configured with `secret` and `algorithms: ["RS256"]` and no `issuer` or `audience` assertion (`webapp/src/backend/middleware/auth.ts:11-18`), matching `getVerifiedAuthPayload` (`auth.ts:410-415`). `JWT_ISSUER` is set on signing (`backend.ts:56`) and never checked.

### Sessions are stateless JWTs, not Redis-backed

Worth stating explicitly because it is commonly assumed otherwise: **Redis is not a session store here.** There is no `express-session`, no `connect-redis`, and no session middleware anywhere in `webapp/src` (grep: no hits). The `usersessions` Mongo document is written at login but **never read during verification** — `getVerifiedAuthPayload` (`auth.ts:410-426`) and `authMiddleware` (`middleware/auth.ts:9-32`) only verify the signature. Consequences: **tokens cannot be revoked**, and logout merely clears the cookie (`pages.ts:219-222`). This matters for SSO because it means Omlet sessions **outlive any IdP session** by up to 30 days (365 for CLI tokens), regardless of what a proxy in front of it does.

### Identity is read from a cookie only — there is no trusted-header path

```ts
authToken = cookies[config.AUTH_COOKIE_NAME] as string | undefined;
```
— `webapp/src/backend/middleware/requestEnhancer.ts:15-19`

That is the only place a credential enters the application. Grepping `webapp/src` for `X-Forwarded`, `trust proxy`, `remote-user`, `forwarded-user`, `forwarded-email` returns **no hits**, and there is no `Authorization: Bearer` support (which is why the CLI sets the cookie by hand — `cli/node-src/apiClient.ts:208`). This is the single most important constraint on the identity-aware-proxy option: **Omlet cannot consume an identity asserted by a proxy.** A proxy can gate access, but Omlet will still mint and rely on its own session.

### The `/login/test` route is not gated by `ENABLE_TEST_USER` — verified

This was checked specifically, and the prior review's finding is confirmed. `ENABLE_TEST_USER` appears in exactly three places in the application: its type declaration (`backend.ts:29`), its read (`backend.ts:70`, defaulting to `false`), and one single consumer:

```ts
const testUser = config.ENABLE_TEST_USER;
```
— `webapp/src/backend/router/api.ts:259`, inside `GET /api/auth-providers`

That boolean is returned to the frontend, which uses it for one purpose — whether to render a link:

```tsx
{authProviders.testUser && (
    <a className={classes.link} href={getLoginWithTestUserLink()}>
```
— `webapp/src/frontend/pages/auth/Auth.tsx:150-151`

The route itself is registered **unconditionally**, at module scope, with no flag check anywhere in the handler:

```ts
pagesRouter.get("/login/test",
    requestValidator({ query: { schema: joi.object({
        redirect: joi.string().optional(),
        cli: joi.boolean().optional(),
    }).unknown(true) } }),
```
— `webapp/src/backend/router/pages.ts:89-97`

and the handler mints a session with no credential of any kind:

```ts
const { token, isNewUser } = await authenticateTestUser({ isCliSession });
setAuthCookie(res, token);
```
— `webapp/src/backend/router/pages.ts:132-134`

`authenticateTestUser` calls `findTestUser`, a bare lookup on a hardcoded address (`auth.ts:210-216`; `webapp/src/backend/service/user/user.ts:143-149`). `AppEnvType` is referenced in the routers **only** to decide the cookie `secure` flag (`pages.ts:210`, `api.ts:245,328`) — no route is environment-gated, so this endpoint is live in production exactly as it is locally.

Three details that sharpen the risk and were not fully drawn out previously:

- **`?cli=true` yields a 365-day token** (`pages.ts:100` → `isCliSession` → `backend.ts:55`), and **`?redirect=` can exfiltrate it**: `isValidRedirectUrl` permits `http://127.0.0.1:8989` alongside `APP_BASE_URL` (`pages.ts:83-87`), and the token is appended as a query parameter on redirect (`pages.ts:138-142`).
- **The test user is the creator of a real workspace.** Migration `webapp/db-migrations/migrations/20251031000000-add-test-data.js` inserts `test@example.com` *and* a workspace `test-ws` with that user as sole member and `createdBy` — so the bypass lands on an account with workspace-creator rights, not an empty one.
- **Deleting the test user is a genuine mitigation, if a crude one.** `findTestUser` returns `User.fromDoc(doc!)` with a non-null assertion (`user.ts:143-149`), and the `User` constructor dereferences `props.id` immediately (`user.ts:38-46`). With no such document, the handler throws and the route returns a server error rather than a session. **Unverified:** the exact HTTP status returned, which was not tested at runtime.

### Authorisation, since SSO questions usually imply it

Membership is flat: every workspace member has write access, and there are no roles (`webapp/src/backend/service/workspace/workspace.ts:957-983`; documented as such in [`docs/dashboard/workspace-and-account/invite-team-members.md`](./dashboard/workspace-and-account/invite-team-members.md) — "All members in a workspace can… Upload scans with Omlet CLI"). Global admin is a separate `adminusers` collection reachable only by direct database writes, since `markUserAsAdmin` has no callers (`user.ts:151-157`; middleware at `middleware/auth.ts:79-86`). **So even a perfect SSO integration would deliver no group-to-role mapping, because there are no roles to map to.**

## 3. Evidence: what is NOT present

These negatives carry the argument, so each is stated as a specific search over a specific surface.

**No auth-protocol dependencies.** `webapp/package.json` contains **no** `passport` or `passport-*`, no `@node-saml/*`, no `passport-saml`, no `samlify`, no `openid-client`, no `oidc-provider` or `oidc-client`, no `next-auth` or `@auth/*`, no `ldapjs` or `ldapts`, no SCIM library, no `otplib`/`speakeasy`/`@simplewebauthn`, and no password-hashing library (`bcrypt`, `argon2`, `scrypt`). The complete auth-adjacent dependency set is five packages: `@octokit/auth-oauth-user` and `@octokit/core` (`package.json:50-51`), `cookie-parser` (`:55`), `express-jwt` (`:60`), `google-auth-library` (`:61`), and `jsonwebtoken` (`:66`). Every one of them is read and accounted for in [§2](#2-what-self-hosted-omlet-actually-does-for-auth) — none is an unexploited SSO capability. `express-jwt` in particular is **not** an OIDC client; it is verifying Omlet's own RS256 tokens against a locally supplied public key (`middleware/auth.ts:11-18`), with no JWKS URI and no `jwks-rsa` dependency.

**No auth-protocol code.** A case-insensitive grep of `webapp/src` for `saml`, `oidc`, `openid`, `open_id`, `scim`, `ldap`, `passport`, `sso`, `kerberos`, `entra`, `adfs`, `shibboleth`, `wsfed`, `jwks` and `well-known` returns **zero hits**. The same grep over `webapp/create-env.ts`, `webapp/create-test-env.ts`, `webapp/db-migrations/`, `webapp/docker-compose.yml`, `webapp/Dockerfile` and `webapp/local.Dockerfile` also returns **zero hits**. This is confirmed absence, not a failure to find.

**No MFA of any kind.** A grep of `webapp/src` for `mfa`, `totp`, `2fa`, `two-factor`, `webauthn`, `passkey`, `authenticator` and `password` returns **zero hits**. There is no password field on `UserDoc` (`webapp/src/backend/service/user/models.ts:35-88`) — self-hosted Omlet has **no local password authentication at all**, so there is no first factor for a second factor to sit behind.

**No configuration surface for an IdP.** The full backend config interface is 38 keys (`webapp/src/config/backend.ts:13-50`). The auth-relevant ones are exhaustively:

| Variable | Default | What it does |
| --- | --- | --- |
| `JWT_PUBLIC_KEY_BASE64` | **required** | RS256 public key for verifying Omlet's own session tokens (`backend.ts:57`) |
| `JWT_PRIVATE_KEY_BASE64` | **required** | RS256 private key for signing them (`backend.ts:58`) |
| `APP_BASE_URL` | **required** | Host used to build both OAuth redirect URIs and the redirect allowlist (`backend.ts:73`, `auth.ts:218,297`, `pages.ts:85`) |
| `GOOGLE_CLIENT_ID` / `_SECRET` | `""` | Google OAuth credentials; empty disables the provider (`backend.ts:74-75`, gated at `api.ts:256`) |
| `GITHUB_CLIENT_ID` / `_SECRET` | `""` | GitHub OAuth credentials; empty disables the provider (`backend.ts:77-78`, gated at `api.ts:257`) |
| `EMAILS_ENABLED` | `false` | Shows the email magic-link option; the sender is a stub (`backend.ts:69`, `api.ts:258`) |
| `ENABLE_TEST_USER` | `false` | **Only** shows/hides the test-user link on the login page (`backend.ts:70` → `api.ts:259` → `Auth.tsx:150`) |
| `INVITE_LIFETIME_MSEC` | 365 days, **hardcoded** | Workspace invite validity (`backend.ts:80`) |

Not configurable at all, because they are hardcoded constants: `JWT_ALGO` (`RS256`), `JWT_EXPIRY` (`30d`), `JWT_EXPIRY_CLI` (`365d`), `JWT_ISSUER` (`omlet.dev`), the cookie names, `GOOGLE_LOGIN_PATH` (`/auth/google/login`) and `GITHUB_LOGIN_PATH` (`/auth/github/login`) — `backend.ts:53-79`. **There is no environment variable through which any IdP other than Google or GitHub could be pointed at this application.** `webapp/.env.example:28-38` documents only the four Google/GitHub values under auth (and, notably, does not document `ENABLE_TEST_USER` at all).

**No deployment artefact that suggests SSO.** There are **no Helm charts, no Kubernetes manifests and no values files** anywhere in the repository (`find` for `Chart.yaml`, `values*.y*ml`, `*helm*`: nothing outside a stale worktree copy of `.env.example`). `webapp/docker-compose.yml` defines three services — Mongo, Redis, the app — with no proxy, no auth sidecar, and ports 3000/3001/24678 published directly to the host.

**No security middleware that a fronted deployment would rely on.** A grep of `webapp/src` and `webapp/package.json` for `rate-limit`, `csrf`, `helmet`, `samesite` and `cors` returns **zero hits**. No `app.set("trust proxy", …)` (`webapp/src/backend/app.ts:52-107`), which means `req.ip` behind a proxy will be the proxy's address — relevant to the logging finding in the prior review, and to any IP-based control.

**No documentation of SSO.** Across all 50 Markdown files under `docs/`, the only mention of authentication is one bullet in [`docs/migrating-from-the-hosted-version.md:30`](./migrating-from-the-hosted-version.md): "**Set up real authentication** (Google or GitHub OAuth) and disable the test user with `ENABLE_TEST_USER=false`." There is no auth, SSO or security document in the docs tree. `README.md:65-105` documents Google OAuth, GitHub OAuth and stubbed email login, and nothing else; it states twice that the callback paths are fixed ("The redirect path is fixed at `/auth/google/login` — only the host part (`APP_BASE_URL`) is configurable", `README.md:80`).

**The auth code has not been touched since the code was open-sourced.** `git log` over `webapp/src/backend/service/auth/`, `webapp/src/backend/router/pages.ts` and `webapp/src/backend/middleware/auth.ts` returns **exactly one commit** — `6706a81`, "Initial commit", Merih Akar, **29 April 2026**. (`webapp/src/config/backend.ts` has one further commit, `2ef0221` of 8 August 2026, which is Jetstar's own backfill change and touches no auth setting.) Upstream `zeplin/omlet` has **three commits in total** across the whole repository, the last on **9 July 2026**, none of them auth-related (`gh api repos/zeplin/omlet/commits`). **No SSO work is in progress.**

## 4. Hosted SaaS vs self-hosted

This distinction is usually the crux of an "does it support SSO" question. Here it turns out **not** to be — because the hosted product did not advertise SSO either.

| | **Zeplin** (the design product) | **Omlet hosted SaaS** (winding down) | **Omlet self-hosted** (`webapp/`, this repo) |
| --- | --- | --- | --- |
| SAML SSO | **Yes** — Enterprise plan only | **Not advertised on any tier** | **No** |
| SCIM provisioning | **Yes** — Enterprise plan | Not advertised | **No** |
| MFA | **Yes** — Enterprise plan | Not advertised | **No** |
| Federated login | — | Google / GitHub OAuth | Google / GitHub OAuth |
| Local passwords | — | — | **None** |
| Roles / RBAC | Yes | Unverified | **No** — flat membership |

- **Zeplin the design tool does sell SAML SSO, and this is the most likely source of a mistaken "Omlet supports SSO" belief.** [support.zeplin.io/en/articles/3252122-enterprise-sso-with-zeplin](https://support.zeplin.io/en/articles/3252122-enterprise-sso-with-zeplin) states: "You can use SAML-based single sign-on (SSO) to give your users access to **Zeplin** through an Identity Provider of your choice… This feature is currently only available to teams on the Enterprise Plan." The article names Zeplin throughout and **never mentions Omlet**. A whole collection of per-IdP guides exists (Okta, Entra ID, OneLogin, ADFS, Keycloak, JumpCloud, generic SAML 2.0) at [support.zeplin.io/en/collections/1876035-setting-up-sso](https://support.zeplin.io/en/collections/1876035-setting-up-sso), all framed around Zeplin workspaces and design Projects. [zeplin.io/pricing](https://zeplin.io/pricing/) lists "SAML-based Single Sign-on (SSO)", "Multi Factor Authentication (MFA)" and "User provisioning controls (SAML)" as **Enterprise-plan** features. **None of this applies to Omlet, hosted or self-hosted.**
- **One first-party passage could be misread as bridging the two, and should be rebutted explicitly.** Zeplin's [security whitepaper](https://support.zeplin.io/en/articles/2472293-security-whitepaper) says "Omlet is our newest addition to the Zeplin family… Omlet implements the same security controls as the rest of the Zeplin ecosystem — so when we refer to Zeplin in this article, those same controls are in place for Omlet as well," and, under Access Control, "We can leverage your Enterprise-grade access control systems such as SAML and SCIM as well, so access to your **Projects** can be completely aligned with your Enterprise policies." This is a blanket statement about Zeplin's **hosted SaaS** with the SAML sentence scoped to Zeplin Projects. It is not an Omlet SSO claim, and the code in this repository refutes any reading of it as one. If it appears in a questionnaire response, reject it on that scoping.
- **The hosted Omlet product itself never advertised SSO.** [omlet.dev/pricing](https://omlet.dev/pricing/) lists Free / Intro / Advanced with **no Enterprise or contact-sales tier**, and the strings SSO, SAML, single sign-on, SCIM and OIDC are **absent from the page**. So the hosted-versus-self-hosted split is *not* where the SSO gap comes from — **there is no SSO feature that was lost in the move to open source.** That is a mildly reassuring finding: nothing has been withheld.
- **The former hosted security documentation is gone, not migrated.** [docs.omlet.dev](https://docs.omlet.dev/) 301-redirects to [github.com/zeplin/omlet/blob/main/docs/README.md](https://github.com/zeplin/omlet/blob/main/docs/README.md), and deep links collapse to the same target — `https://docs.omlet.dev/security/security-in-omlet`, a page that existed under the hosted product, now 301s to the generic docs README. **The content is not recoverable from the first-party site**, so no claim should be made about what it said.
- **What self-hosted actually loses relative to hosted is accounts, not SSO.** [`docs/migrating-from-the-hosted-version.md`](./migrating-from-the-hosted-version.md) instructs migrating teams to set up Google or GitHub OAuth and re-invite people; user accounts do not transfer.

## 5. Upstream signals

**There is no SSO request, roadmap item, or maintainer statement upstream — the topic has never been raised.** Verified with the authenticated `gh` CLI on 10 August 2026: `gh search issues --repo zeplin/omlet` for each of `sso`, `saml`, `oidc`, `single sign`, `oauth`, `authentication`, `ldap`, `scim` returns **an empty result set for every term**. The full issue list is five items and the full PR list is five items, enumerated below; none concerns SSO.

| # | Type | Title | Opened | State |
| --- | --- | --- | --- | --- |
| 1 | Issue | Dev command doesn't work | 5 May 2026 | Closed |
| 2 | Issue | [Feature Request]: Compound Component Detection | 6 May 2026 | Open |
| 3 | Issue | [Bug] Stale package entries in Nx monorepos | 19 May 2026 | Closed |
| 8 | Issue | Support for other frameworks, specifically Vue SFC | 16 July 2026 | Open |
| 9 | Issue | CLI: scan crashes on nested conditional `exports` | 18 July 2026 | Open (Jetstar-filed) |
| 4 | PR | Exclude removed packages from workspace index | 8 June 2026 | **Merged** |
| 5 | PR | Add "break down by custom property" to analytics | 19 June 2026 | Closed unmerged |
| 6 | PR | Add Component Props page | 19 June 2026 | Closed unmerged |
| 7 | PR | **added Gitlab login support** | 29 June 2026 | **Open** |
| 10 | PR | Support nested exports | 21 July 2026 | Open (Jetstar-filed) |

**PR #7 is the only auth-related upstream activity, and it is the one signal that qualifies the prior review.** [github.com/zeplin/omlet/pull/7](https://github.com/zeplin/omlet/pull/7), opened 29 June 2026 by `Trisky`, adds a fourth login provider. Two things matter about it:

1. **It received a maintainer code review on 9 July 2026**, from `aykutbulca`: "The PR seems consistent with the rest of the codebase; I have just one small naming suggestion. Since this file already lives under **service/auth**, the auth prefix in **authGitlab.ts** feels redundant." The PR has not moved since. So the provider-extension path is **reviewed but stalled**, which is a slightly better picture than "ignored" — and it tells us a Zeplin-side reviewer is willing to accept new providers in principle. **Unverified:** whether `aykutbulca` is a Zeplin employee — the GitHub profile has no company, name or bio set, and no first-party source names them.
2. **It is GitLab-specific OAuth2 with a configurable host, not generic OIDC.** The diff introduces `GITLAB_BASE_URL` (defaulting to `https://gitlab.com`), `GITLAB_CLIENT_ID`, `GITLAB_CLIENT_SECRET`, requests the `read_user` scope, and calls GitLab-specific endpoints — `new URL("/oauth/authorize", config.GITLAB_BASE_URL)`, `/oauth/token`, and `/api/v4/user`. Because the host is configurable, it explicitly supports self-hosted GitLab ("Added Gitlab login support, included self hosted gitlab"). It touches **14 files**, including `LoginProviderType` in `models.ts`, the provider registry in `auth.ts`, `config/backend.ts`, `.env.example`, `create-env.ts`, `api.ts`, and four frontend files. **That file list is the accurate cost estimate for adding a Jetstar-IdP provider natively** — see [§6](#6-implications-for-a-self-hosted-jetstar-deployment).

**Maintenance context.** `zeplin/omlet` (via `gh api`, 10 August 2026): created 29 April 2026, MIT, not archived, 60 stars, 3 forks, 5 open issues, **last push 9 July 2026**, three commits total. The open-source [announcement of 28 April 2026](https://omlet.dev/blog/omlet-open-source/) says "supporting it properly would require a level of customization that just wasn't sustainable for us as a business", invites contributions, and **names no maintainer, successor org, or roadmap**. It does not mention SSO, SAML, OIDC or authentication anywhere. **No first-party source anywhere states that SSO is planned or coming.**

## 6. Implications for a self-hosted Jetstar deployment

Two viable options, and one that is not viable.

### Option A — identity-aware proxy in front of Omlet (recommended, and a deployment change only)

Terminate Jetstar SSO at a reverse proxy or gateway before traffic reaches Omlet, inheriting the IdP's MFA. This requires **no code change**, but the code imposes five specific constraints that must be designed for. Each is cited because each is a real gap, not a caveat.

1. **Every built-in login route must be blocked at the proxy, and `/login/test` is the one that will be missed.** The routes are `/login`, `/login/email` (`pages.ts:152`), `/auth/:provider` (`pages.ts:226`), `/auth/:provider/login` (`pages.ts:257`), `POST /api/auth-request` (`api.ts:270`), and **`/login/test` (`pages.ts:89`)**. Because `ENABLE_TEST_USER=false` gates only a link (`api.ts:259` → `Auth.tsx:150`), and no route is environment-gated (`AppEnvType` is used only for the cookie `secure` flag), the last of these is an unauthenticated session-minting endpoint in production. Note that `README.md:69` says setting the flag makes the test user "disappear from the login page" — which is literally accurate and reads as a much stronger control than it is.
2. **Direct-port access bypasses the proxy entirely.** `webapp/docker-compose.yml` publishes 3000, 3001 and 24678 to the host, and there is no allowlist, no `trust proxy` setting and no check on `Host` or forwarded headers anywhere in `webapp/src/backend/app.ts:52-107`. Anyone who can reach the container port can reach `/login/test`. **The app must be bound to a private network with the proxy as the only ingress**, and the supplied compose file must not be used as a production topology.
3. **The proxy's identity cannot be passed through — Omlet will still issue its own session.** `requestEnhancer.ts:15-19` reads the cookie and nothing else; there is no header-based identity path (confirmed absent). So a proxy deployment means *two* independent sessions: the IdP's, and a 30-day Omlet JWT behind it. Combined with the fact that **tokens are never checked against the `usersessions` collection** (`auth.ts:410-426`) and logout only clears a cookie (`pages.ts:219-222`), an Omlet session survives IdP de-provisioning for up to 30 days — **365 days for a CLI token**. De-provisioning therefore requires deleting the Mongo user or rotating the RSA keypair, which signs everyone out.
4. **User provisioning stays manual, and is invite-based.** With the login routes blocked, one of the OAuth providers must still be configured for accounts to be created at all, since `authenticateUser` is the only user-creation path (`auth.ts:183-197`) and workspace access comes from invites (`auth.ts:152-181`; [`docs/dashboard/workspace-and-account/invite-team-members.md`](./dashboard/workspace-and-account/invite-team-members.md)). There is no SCIM, no directory sync, and no bulk provisioning. Note the invite link "doesn't expire until you reset it, and allows multiple members to join" (same doc), which is a standing self-service join path that must be managed.
5. **Session fixation and CSRF are unmitigated.** The OAuth `state` payload is base64 JSON with no signature or HMAC (`pages.ts:34-56`), and there is **no CSRF token, no `SameSite` attribute on the auth cookie** (`pages.ts:212-216`), and no `helmet`, `cors` or rate-limiting middleware (confirmed absent). Separately, `/login/test?cli=true&redirect=http://127.0.0.1:8989/…` will hand a 365-day token to a loopback origin the redirect allowlist explicitly permits (`pages.ts:83-87`, `:138-142`). A proxy does not fix any of this for authenticated users; it only reduces who can reach it.

### Option B — build a native provider modelled on PR #7 (small, and possibly worth it)

If Jetstar's IdP speaks OAuth2/OIDC (Entra ID, Okta, Ping), adding it natively is a bounded change with a working template. PR #7 shows the shape: a new `LoginProviderType` enum member (`models.ts:5-9` — remember it is also the Mongoose schema `enum` at `user/models.ts:122-125`), a new module under `service/auth/`, a fourth entry in the `authProviders` record (`auth.ts:390-403`), three or four new config keys, one boolean in `GET /api/auth-providers` (`api.ts:254-268`), and four frontend files. **Roughly 14 files.** Because the provider registry keys the route validators (`pages.ts:230,261`), the new callback path appears automatically at `/auth/<name>/login`.

This is materially better than Option A on three of the five points above: it puts Jetstar's IdP in the loop at login (so MFA is enforced by the IdP directly), it makes provisioning follow from the IdP's own account lifecycle, and it removes the need for a second identity layer. It does **not** fix token revocation, roles, CSRF, or `/login/test` — those are independent defects. And it should implement proper ID-token signature verification rather than copying the existing Google path, which uses `jwt.decode` (`auth.ts:256-258`) and relies on the TLS channel of the code exchange.

### Not viable: relying on anything SSO-shaped that already exists

There is nothing to configure. Google or GitHub OAuth is genuine delegated authentication and will inherit those tenants' MFA — **so if Jetstar's IdP is Google Workspace, restricting the Google OAuth client to the Jetstar tenant is a legitimate, low-effort answer to the SSO question**, and should be checked before either option above is scoped. But it authenticates against Google or GitHub, not against a Jetstar SAML/OIDC IdP, and gives no central de-provisioning into Omlet, no group-to-role mapping (there are no roles), and no SCIM.

### Go-live prerequisites, restated concretely

- Patch `webapp/src/backend/router/pages.ts:89` to return 404 unless `config.ENABLE_TEST_USER`; block `/login/test` at the proxy as belt and braces; roll back migration `20251031000000-add-test-data.js` and delete the `test@example.com` user and `test-ws` workspace.
- Bind the app to a private network; do not publish 3000/3001 to any host reachable by users; do not use `webapp/docker-compose.yml` as-is.
- Decide Option A or B against Jetstar's actual IdP before build, since the two have different provisioning models.
- Accept or remediate, in writing: no token revocation, no `SameSite`/CSRF, no roles, no rate limiting on `POST /api/auth-request`, 365-day non-revocable CLI tokens.

## 7. Open questions and Unverified items

- **Unverified — is `aykutbulca` a Zeplin maintainer?** Their GitHub profile has no company, name or bio, and no first-party source identifies them. This matters only for how much weight the PR #7 review carries as a signal of upstream intent. Settled by: a commit from that account on `zeplin/omlet`, a `zeplin.io` email in a commit trailer, or an explicit statement by Zeplin.
- **Unverified — the HTTP behaviour of `/login/test` when the test user has been deleted.** Reading `user.ts:143-149` and `:38-46`, the non-null assertion means a `TypeError` and therefore a 5xx via `errorMiddleware`, but this was **not tested at runtime**. Settled by: deleting the user on a scratch instance and issuing the request. Worth doing, because a 500 that leaks a stack trace is a different finding from a clean 404.
- **Unverified — whether the `usersessions.user` unique constraint is actually enforced.** The Mongoose schema declares `unique: true` (`webapp/src/backend/service/user/models.ts:116-121`), `autoIndex` is not disabled (`webapp/src/backend/service/database.ts:16`), but migration `20220920172129-add-indexes.js:44-45` pre-creates a **non-unique** index named `user_1` on the same field. Which wins determines whether `createUserSession` (`user.ts:95-101`, a plain `.save()`) accumulates one session document per login or throws a duplicate-key error on the second login for the same user. Because verification never reads the collection (`auth.ts:410-426`), this has no security consequence today — but it would matter to anyone implementing token revocation. Settled by: `db.usersessions.getIndexes()` on a migrated instance.
- **Unverified — what the retired hosted security page claimed.** `https://docs.omlet.dev/security/security-in-omlet` now 301s to the generic GitHub docs README; the content is not available from any first-party source. No claim should be made about it either way.
- **TO CONFIRM (Jetstar-internal)** — what is Jetstar's actual IdP, and does it speak SAML only or also OAuth2/OIDC? This is the single input that decides between Option A and Option B, and whether the Google Workspace shortcut applies.
- **TO CONFIRM (Jetstar-internal)** — does an identity-aware proxy satisfy the Jetstar authentication standard for an application that maintains its own 30-day non-revocable session behind it, with no role model and no audit log?
- **TO CONFIRM (Jetstar-internal)** — who owns the fork changes required as go-live prerequisites, given upstream has three commits and no `SECURITY.md` to report the `/login/test` finding to?

## 8. Sources

**In-repo code and docs — highest trust, read directly on 10 August 2026. All `[primary]`.**

- `webapp/src/backend/service/auth/auth.ts` — provider registry (`:390-403`), Google flow (`:218-295`), GitHub flow (`:297-360`), email flow (`:363-383`), token signing (`:88-129`), verification (`:410-442`), test-user auth (`:210-216`), JIT provisioning (`:140-208`). `[primary]`
- `webapp/src/backend/service/auth/models.ts:5-9` — the three-member `LoginProviderType` enum. `[primary]`
- `webapp/src/backend/router/pages.ts` — `/login/test` (`:89-150`), `/login` (`:152-207`), cookie (`:209-217`), logout (`:219-222`), `/auth/:provider` (`:226-255`), callback (`:257-336`), redirect allowlist (`:83-87`), unsigned state (`:34-56`). `[primary]`
- `webapp/src/backend/router/api.ts:254-303` — `GET /api/auth-providers` (the sole `ENABLE_TEST_USER` consumer, `:259`) and `POST /api/auth-request`. `[primary]`
- `webapp/src/backend/middleware/auth.ts:9-86` — `express-jwt` configuration, public-share auth, admin middleware. `[primary]`
- `webapp/src/backend/middleware/requestEnhancer.ts:15-19` — cookie-only identity extraction. `[primary]`
- `webapp/src/config/backend.ts:13-93` — the complete config surface, including hardcoded JWT and OAuth path constants. `[primary]`
- `webapp/src/backend/service/user/user.ts` — `findTestUser` (`:143-149`), `createUserSession` (`:95-101`), `markUserAsAdmin`/`isAdminUser` (`:151-165`), `User` constructor (`:38-46`). `[primary]`
- `webapp/src/backend/service/user/models.ts:35-88,109-137,139-152` — user, session and admin schemas; no password field. `[primary]`
- `webapp/src/frontend/pages/auth/Auth.tsx:105-160` and `webapp/src/frontend/models/AuthProviders.ts:1-14` — the login page and its four-provider shape. `[primary]`
- `webapp/src/backend/app.ts:52-107` and `webapp/src/backend/router/router.ts` — middleware stack (no helmet/cors/csrf/rate-limit, no `trust proxy`) and router mounts. `[primary]`
- `webapp/package.json:50-66` — the complete auth-adjacent dependency set. `[primary]`
- `webapp/.env.example:28-38` — the documented auth environment surface. `[primary]`
- `webapp/docker-compose.yml` — development-grade topology, ports published to host. `[primary]`
- `webapp/db-migrations/migrations/20251031000000-add-test-data.js` — creates `test@example.com` and workspace `test-ws`. `[primary]`
- `webapp/db-migrations/migrations/20220920172129-add-indexes.js:42-46` — non-unique `user_1` index on `usersessions`. `[primary]`
- `README.md:65-105` — the only first-party auth setup documentation. `[primary]`
- [`docs/migrating-from-the-hosted-version.md:30`](./migrating-from-the-hosted-version.md) — the sole auth mention in the docs tree. `[primary]`
- [`docs/dashboard/workspace-and-account/invite-team-members.md`](./dashboard/workspace-and-account/invite-team-members.md) — flat membership and non-expiring invite links. `[primary]`
- `git log` over the auth files; `gh api repos/zeplin/omlet/commits`; `gh issue list`, `gh pr list`, `gh search issues`, `gh pr view 7`, `gh pr diff 7` on `zeplin/omlet` — all run 10 August 2026. `[primary]`

**First-party web sources — accessed 10 August 2026.**

- [github.com/zeplin/omlet](https://github.com/zeplin/omlet) — README; no SSO/SAML/OIDC mention; documents Google OAuth, GitHub OAuth, stubbed email. `[primary]`
- [github.com/zeplin/omlet/pull/7](https://github.com/zeplin/omlet/pull/7) — GitLab login PR, opened 29 June 2026, maintainer review 9 July 2026, still open. `[primary]`
- [omlet.dev/blog/omlet-open-source](https://omlet.dev/blog/omlet-open-source/) — 28 April 2026 wind-down and open-sourcing announcement; no mention of SSO or auth; no named maintainer or roadmap. `[primary]`
- [omlet.dev/pricing](https://omlet.dev/pricing/) — Free / Intro / Advanced; no Enterprise tier; SSO, SAML, SCIM and OIDC absent from the page. `[primary]`
- [omlet.dev](https://omlet.dev/) — still markets the hosted dashboard with an open-source banner; no auth or SSO content. `[primary]`
- [docs.omlet.dev](https://docs.omlet.dev/) — observed 301 to [github.com/zeplin/omlet/blob/main/docs/README.md](https://github.com/zeplin/omlet/blob/main/docs/README.md); deep links including `/security/security-in-omlet` collapse to the same target. `[primary]`
- [support.zeplin.io/en/articles/3252122-enterprise-sso-with-zeplin](https://support.zeplin.io/en/articles/3252122-enterprise-sso-with-zeplin) — SAML SSO for **Zeplin**, Enterprise plan only; Omlet not mentioned. `[primary]`
- [support.zeplin.io/en/collections/1876035-setting-up-sso](https://support.zeplin.io/en/collections/1876035-setting-up-sso) — per-IdP Zeplin SSO guides and SCIM. `[primary]`
- [support.zeplin.io/en/articles/2472293-security-whitepaper](https://support.zeplin.io/en/articles/2472293-security-whitepaper) — the "same security controls… in place for Omlet as well" passage, and SAML/SCIM scoped to Zeplin Projects. `[primary]`
- [zeplin.io/pricing](https://zeplin.io/pricing/) — SAML SSO, MFA and SAML user provisioning as Enterprise-plan Zeplin features. `[primary]`

**Secondary sources:** none were relied on for any claim in this note. Web search was used only to locate the first-party pages above.

---

## Addendum — Setting up GitHub OAuth (added 10 August 2026)

Following the decision that GitHub auth is acceptable, this section records the concrete
setup path and the constraints that come with it. All line references verified against
source on 10 August 2026.

### The flow, as implemented

1. User hits `GET /auth/github` (`webapp/src/backend/router/pages.ts:226`). The `state`
   parameter is built by `encodeStatePayload` — base64 JSON carrying `isCli` and
   `redirect` (`pages.ts:40-42`).
2. Server 302s to `https://github.com/login/oauth/authorize` with scope
   `read:user user:email` (`service/auth/auth.ts:305-309`).
3. GitHub redirects back to `GET /auth/github/login` (`pages.ts:257`), the path being
   `${APP_BASE_URL}/auth/github/login` (`auth.ts:297`, `config/backend.ts:79`).
4. `authGithubUser` exchanges the code via `@octokit/auth-oauth-user`, then calls
   `GET /user` and `GET /user/emails` (`auth.ts:318-333`).
5. Only **verified** emails are kept; the primary verified address becomes the account
   email (`auth.ts:335-337`). Identity is keyed on the numeric GitHub user ID
   (`auth.ts:343`).
6. `authenticateUser` looks up by provider + external ID, else by email (linking the
   GitHub identity onto an existing account), else **auto-registers a new user**
   (`auth.ts:183-197`). A JWT session cookie is then issued (`auth.ts:205`).

### Setup steps

Identical for local and production; only the URLs differ.

1. Create a GitHub **OAuth App** (not a GitHub App) — Settings → Developer settings →
   OAuth Apps → New OAuth App.
   - Homepage URL: the `APP_BASE_URL` value.
   - Authorization callback URL: `${APP_BASE_URL}/auth/github/login` — must match
     exactly, as the same constant is sent as `redirect_uri` at both the authorize and
     token-exchange steps (`auth.ts:297,309,324`).
2. Set `GITHUB_CLIENT_ID` and `GITHUB_CLIENT_SECRET` in `webapp/.env`
   (`.env.example:34-38`).
3. Ensure `APP_BASE_URL` and `VITE_APP_BASE_URL` agree.

The GitHub button only renders when **both** the ID and secret are non-empty —
`GET /api/auth-providers` computes `Boolean(GITHUB_CLIENT_ID) && Boolean(GITHUB_CLIENT_SECRET)`
(`router/api.ts:257`) and the login page keys off that response.

### Local testing

Supported, and the fastest way to validate the flow.

- `cd webapp && npm install && npm run dev`. The `dev` script chains
  `create-env` → `docker:infra` → backend and frontend concurrently
  (`webapp/package.json:23`), so Mongo and Redis come up via `docker-compose.yml`.
- `create-env.ts` writes `.env` with generated RSA JWT keys, `MW_PORT=3001`,
  `APP_BASE_URL=http://localhost:3001` and empty GitHub credentials
  (`create-env.ts:36-59`).
- **It skips creation entirely if `.env` already exists** (`create-env.ts:28-31`), and
  otherwise lets real environment variables override each default
  (`create-env.ts:61-67`). So either export `GITHUB_CLIENT_ID`/`GITHUB_CLIENT_SECRET`
  before the first run, or edit `.env` afterwards.
- Register a second OAuth App for local use with callback
  `http://localhost:3001/auth/github/login`. GitHub permits plain HTTP for localhost
  callbacks, so no tunnel is needed.
- Note `create-env.ts:43` sets `ENABLE_TEST_USER=true` for local development — expected
  locally, but see the main note: the flag does not gate the `/login/test` route.

### Constraints this choice carries

- **github.com is hardcoded.** The authorize URL is a literal (`auth.ts:305`) and the
  Octokit helper defaults to github.com. GitHub Enterprise **Cloud** works, since it
  authenticates against github.com. GitHub Enterprise **Server** (self-hosted) does
  **not**, and would need a code change — compare upstream PR #7, which made the GitLab
  base URL configurable for exactly this reason.
- **No organisation or email-domain restriction.** `authenticateUser` auto-registers any
  GitHub account that completes the flow (`auth.ts:193`); nothing checks org membership
  or email domain. Restricting an OAuth App to an org limits *org-owned resource access*,
  not who may sign in. On a reachable instance, any github.com user can obtain an account.
- **Self-serve workspace creation.** A user with no workspace is sent to
  `/create-workspace` (`pages.ts:124,201`), so account creation is not a dead end.
  Authorization to existing data still runs through per-workspace invites, but the
  security review should treat "anyone can register" as the accurate description.
- **OAuth `state` is not a CSRF token.** It is unsigned base64 JSON with no nonce and no
  binding to the browser session (`pages.ts:40-56`). The client-ID cookie check that
  would provide that binding is applied **only** to the Email provider
  (`pages.ts:285-296`), so the GitHub and Google callbacks are open to login CSRF — an
  attacker can cause a victim's browser to complete a login as the attacker's identity.
  Worth logging as a finding in its own right.
- Personal GitHub accounts satisfy the flow. If Jetstar's control objective is "only
  corporate identities", GitHub OAuth alone does not deliver it, and MFA remains GitHub's
  to enforce rather than Omlet's.
