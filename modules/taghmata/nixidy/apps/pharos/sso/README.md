# SSO: Pocket ID in front of web apps (oauth2-proxy)

oauth2-proxy runs as Traefik forward auth in namespace `sso`. Any Ingress can
put Pocket ID login in front of its app, and **each Ingress decides which
Pocket ID groups get in**. That covers admin tools (Longhorn, Glance, the
Garage web admin) and apps shared with regular users alike.

Apps with their own Pocket ID login (Kaneo, Forgejo, Argo CD,
Karakeep, Hermes, Aurral) keep it. Never put it in front of non-browser
endpoints: ncps, Garage S3, CouchDB, git over HTTP, the zot registry,
Pocket ID itself.

## When SSO is down: break-glass first

Every SSO app depends on oauth2-proxy **and** Pocket ID. Pocket ID's database
is on Longhorn (`pg-pocket-id-*`, CNPG). In a storage incident Pocket ID can
be down exactly when the Longhorn UI is needed. oauth2-proxy also reads
Pocket ID's discovery document at start, so pods restarted while Pocket ID is
down crash-loop (with back-off of up to 5 min after it returns). Meanwhile
every gated app answers 500.

So in any storage or identity incident, don't wait for the login. Go
straight to the app's Service, bypassing Traefik and the SSO:

```sh
kubectl --context default -n longhorn-system port-forward svc/longhorn-frontend 8080:80
# then http://localhost:8080
kubectl --context default -n glance port-forward svc/glance 8081:80
```

The same works for any protected app's Service.

## Protecting an app

On an Ingress made with the shared helper (`_modules/ingress.nix`):

```nix
ingresses.longhorn-ip-root = {
  # ...
  sso.groups = [ "admin" ];        # any of these groups gets in
};
```

- `groups` takes the keys of `modules/taghmata/_pocketid-groups.nix`
  (`admin`, `users`, `developers`, ...). It is **required**: there is no
  "everyone with a Pocket ID account" default, so nothing is opened by
  accident. A typo fails evaluation, and so does a group name that can't go
  into the query as is.
- The helper adds a forwardAuth Middleware `sso-<groups>` to the Ingress's own
  namespace (Traefik doesn't allow cross-namespace references here), and the
  router annotation. Ingresses with the same groups in one namespace share it.
- Several paths on one host: `paths = [ { path = "/ui"; pathType = "Prefix"; } ... ]`.
- A logged-in user outside the groups gets oauth2-proxy's 403 page.
- **Always go through `sso.groups`.** The Pocket ID client is deliberately
  open to every Pocket ID user (with a verified e-mail), so the group check
  lives only in the Middleware's `allowed_groups`. A hand-written forwardAuth
  to the bare `http://oauth2-proxy.sso.svc.cluster.local/` admits **every**
  Pocket ID user.

A chart that renders its own Ingress (annotations only) isn't covered yet.
Add an app-level Middleware option when the first one needs it.

## What the app receives

- The client's request unchanged, **including its own `Authorization`
  header**. The Garage web admin sends its token there. oauth2-proxy never
  sets that header (the flags are spelled out in `default.nix`), and a
  `Bearer` alone is never a login.
- Identity headers: exactly `X-Auth-Request-User`, `X-Auth-Request-Email`,
  `X-Auth-Request-Groups`, `X-Auth-Request-Preferred-Username`. Traefik deletes
  and re-sets **only these four names** on SSO routes.
  - Other spellings still come straight from the client: `X-Forwarded-User`,
    `X-Forwarded-Email`, `Remote-User`, or `X_Auth_Request_Email` (underscore).
    An app that trusts identity headers must read exactly these names, in a
    stack that doesn't fold `_` into `-`.
  - It is also reachable through its Service from inside the cluster, with
    no headers set at all. Only use header auth where that is acceptable, or
    add a NetworkPolicy that admits only Traefik.

## Users: the e-mail must be verified

oauth2-proxy refuses a login when Pocket ID reports `email_verified: false`:
the callback answers **403 "email not verified"**, and the user lands on
oauth2-proxy's error page. We keep this check on purpose (no
`--insecure-oidc-allow-unverified-email`). An unverified address isn't proof
of who the user is.

To let someone in: Pocket ID admin → Users → the user → mark the e-mail as
verified (or let them verify it), and put them in the right group.

## Sessions and logout

- One session cookie, `_noosphere_sso`, on `.noosphere.uk`: logging in once
  covers every SSO app.
- It lasts as long as the **sign-in at Pocket ID** it came from. Every hourly
  refresh saves a new cookie, but Pocket ID (since v3) revokes the refresh
  token when that sign-in ends, and the next refresh then fails:
  - "Stay signed in" chosen: 7 days after signing in, used or not
    (`session_duration` in `_tofunix/pharos/default.nix`).
  - Not chosen: after 20 minutes without using Pocket ID itself, so the apps
    ask for a new login within about an hour.
  - The `offline_access` scope would let sessions outlive the sign-in, but
    then "Log out of everything" no longer revokes them.
- Paths under `/api/` and `/signalr/` answer 401 without a session, instead of
  redirecting to the login (`api-route`). Only pages start a login, so an app left open in
  another tab can't disturb one.
- The hourly refresh also re-reads the user and their groups. Removing a
  user, or a group membership, takes effect within about an hour.
- **Log out of everything** (also a Glance link, "Sign out"):
  `https://auth.noosphere.uk/oauth2/sign_out?rd=https%3A%2F%2Fid.noosphere.uk%2Fapi%2Foidc%2Fend-session%3Fid_token_hint%3D%7Bid_token%7D`
  - It clears the cookie in this browser.
  - oauth2-proxy puts the session's ID token into `{id_token}`. Pocket ID
    then revokes that session's refresh token, ends its own session, and
    returns to `auth.noosphere.uk`, which redirects to Pocket ID.
  - A bare `/oauth2/sign_out` only clears the cookie in this browser and
    revokes nothing.
- **What remains after logout:** the session is a stateless cookie, so a
  copy of it made before logout (another device, a compromised app under the
  domain) still works until its next refresh. At most an hour, because the
  refresh then fails on the revoked token.
  - Edge case: if the copy refreshed first, the rotated token is the copy's,
    and the hint from the real browser no longer matches it. Use the per-user
    kill switch.
- **The renewed cookie must reach the browser.** Traefik drops cookies set by a
  forwardAuth answer unless they are named in `addAuthCookiesToResponse`; the
  helper names the session cookie and its split parts. Without that, the
  browser keeps sending the old refresh token, and Pocket ID ends the login
  when one comes back more than a minute after its renewal: a logout about an
  hour after every login.
- **Kill switches:**
  - **One user, within ~1 h:** in Pocket ID, disable the user (or remove
    their authorization for the "SSO" client, or their groups). The next
    refresh fails.
  - **Everyone, at once:** regenerate the cookie key. Run
    `clan vars generate luna --generator sso-oauth2-proxy-cookie --regenerate`,
    then render and merge. The pods restart with the new key, and every
    existing cookie is invalid.
- **Trade-off of the shared cookie:**
  - **Replay:** the encrypted, HttpOnly cookie is also sent to every other
    `*.noosphere.uk` app. If one of those were compromised, it could replay
    the cookie against SSO apps it can reach.
  - **CSRF:** sibling subdomains are *same-site*, so `SameSite=Lax` doesn't
    stop a page or script on another `*.noosphere.uk` app (an XSS, or user
    content) from sending credentialed requests to a gated app. Longhorn's
    API has no CSRF token, and a plain `POST` with a `text/plain` body needs
    no preflight. That's still far better than before (no auth at all), but
    only the app's own CSRF defence closes it. Per-host cookies wouldn't.
  - Per-host cookies are the hardening path against replay, if that ever
    matters: `/oauth2/` routed on every protected host, and every host's
    callback listed in Pocket ID. A Redis session store would make logout
    server-side.
- `auth.noosphere.uk` serves only `/oauth2/*`. Its root (with or without a
  query) redirects to Pocket ID, a page every user may open (Glance is
  admins-only). Other paths are 404.

## Reach: LAN/VPN only (Pangolin later)

Today `auth.noosphere.uk` and every SSO app resolve only through Blocky (LAN,
VPN). Publicly they land on Pangolin, which has no resource for them.

To publish an SSO app through Pangolin later (e.g. for family outside the
VPN):

1. Add a Pangolin resource for **`auth.noosphere.uk`** (target: the cluster's
   Traefik, HTTPS). The browser must reach `/oauth2/callback` there, or the
   login fails after Pocket ID. `id.noosphere.uk` must be reachable too.
2. Add the app's host as a Pangolin resource to the same Traefik target.
3. Decide whether Pangolin's own authentication stays on for these
   resources. With it on, users log in twice (Pangolin, then Pocket ID
   through oauth2-proxy). With it off, oauth2-proxy is the only gate, so
   check the app's `sso.groups` first.
4. Nothing changes in this app: the cookie domain and redirect whitelist
   already cover every `*.noosphere.uk` host.

## Moving parts

- `default.nix`: oauth2-proxy (nixhelm chart, 2 replicas, PodDisruptionBudget),
  the `auth.noosphere.uk` Ingresses and the root redirect.
- `_modules/ingress.nix`: the `sso` and `paths` options.
- `modules/taghmata/_pocketid-groups.nix`: the group table (tofunix and the
  helper).
- `_tofunix/pharos/clients.nix` → `sso`: the Pocket ID client "SSO" (no
  client-level groups) and its Secret `sso/sso-oidc`.
- `reliquary/sso`: the cookie key (clan var `sso-oauth2-proxy-cookie`).
  Regenerating it logs everyone out.
