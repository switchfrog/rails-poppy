# rails-poppy

Rack middleware and Railtie for [Personal Agent Protocol (Poppy 1.0)](https://personalagentprotocol.org/docs/1.0/spec.md) discovery in Rails 7.2 and 8.x (Ruby 3.2+). Serves `/.well-known/poppy.json` and `/.well-known/oauth-protected-resource` so personal AI agents can find your site, APIs, and OAuth server.

Dropping a static `poppy.json` file into `public/.well-known/` breaks down when staging or review apps advertise your production domain, or when a catch-all Rails route returns `200 text/html` on `/.well-known/oauth-protected-resource` where agents expect a JSON `404`. `RailsPoppy::Middleware` checks the incoming `Host` header on both `.well-known` paths: unlisted hosts return a JSON `404`, and when OAuth isn't configured, `poppy.json` serves `200` guest discovery while `oauth-protected-resource` returns a JSON `404`. All other URLs pass straight through to Rails.

For apps using Devise, the companion `devise-poppy` (not yet released) binds [Poppy browser-session joins](https://personalagentprotocol.org/docs/1.0/spec.md#web-browsing) to Warden scopes. It uses `config.devise_poppy` and replaces this middleware. Don’t mount both discovery handlers.

## Install

```sh
bundle add rails-poppy
```

## Quick start

Set `Rails.application.config.poppy` in `config/initializers/poppy.rb` (or `config.poppy` inside `config/application.rb`):

```ruby
# config/initializers/poppy.rb
Rails.application.config.poppy = {
  organization: { name: "Shop", domain: "shop.example" }
}
```

### Testing locally

Poppy requires a dotted domain or canonical IPv4 address, so opening `http://localhost:3000/.well-known/poppy.json` in a browser will always return `404`.

To test against `bin/rails server` right away, pass your configured `Host` header to `curl`:

```sh
curl -H 'Host: shop.example' http://localhost:3000/.well-known/poppy.json
```

```json
{
  "protocol_version": "1.0",
  "organization": { "name": "Shop", "domain": "shop.example" },
  "web": {}
}
```

`web: {}` advertises ordinary signed-out web browsing. Until you configure `oauth`, `GET /.well-known/oauth-protected-resource` with `Host: shop.example` returns HTTP `404` JSON (`{"error":"not_found"}`).

If you want to inspect the endpoint in a browser during local development, allow `127.0.0.1:3000` (or a local `.test` domain like `shop.test:3000`) when `Rails.env.local?` is true and open `http://127.0.0.1:3000/.well-known/poppy.json`:

```ruby
# config/initializers/poppy.rb
Rails.application.config.poppy = {
  organization: { name: "Shop", domain: "shop.example" },
  hosts: Rails.env.local? ? ["shop.example", "127.0.0.1:3000"] : ["shop.example"]
}
```

You can also check host isolation, `HEAD` responses, and `404` headers against a running `bin/rails server` with [`poppy-conformance`](https://github.com/switchfrog/poppy-conformance) (Node.js 22.18+):

```sh
npx poppy-conformance --url http://127.0.0.1:3000 --host shop.example
```

## Advertising APIs and OAuth

```ruby
# config/initializers/poppy.rb
Rails.application.config.poppy = {
  organization: {
    name: "Shop",
    domain: "shop.example",
    logo_uri: "https://shop.example/logo.png"
  },
  web: {
    browser_session_endpoint: "https://shop.example/join"
  },
  apis: [
    { type: "openapi", url: "https://shop.example/openapi.json", description: "Orders" },
    { type: "mcp", url: "https://shop.example/mcp", description: "Search products" }
  ],
  oauth: {
    issuer: "https://id.example",
    scopes_supported: %w[orders:read poppy:browser-sign-in],
    scopes: {
      "orders:read" => "Read orders",
      "poppy:browser-sign-in" => "Browse signed in with the access you approve"
    },
    scope_hints: {
      "orders:read" => { changes: "none", personal_data: true }
    }
  }
}
```

With `oauth` configured, `GET /.well-known/oauth-protected-resource` returns [RFC 9728](https://www.rfc-editor.org/rfc/rfc9728) metadata:

```json
{
  "resource": "https://shop.example",
  "authorization_servers": ["https://id.example"],
  "scopes_supported": ["orders:read", "poppy:browser-sign-in"]
}
```

And `GET /.well-known/poppy.json` returns:

```json
{
  "protocol_version": "1.0",
  "organization": {
    "name": "Shop",
    "domain": "shop.example",
    "logo_uri": "https://shop.example/logo.png"
  },
  "web": {
    "browser_session_endpoint": "https://shop.example/join"
  },
  "apis": [
    { "type": "openapi", "url": "https://shop.example/openapi.json", "description": "Orders" },
    { "type": "mcp", "url": "https://shop.example/mcp", "description": "Search products" }
  ],
  "auth": {
    "issuer": "https://id.example",
    "scopes": {
      "orders:read": "Read orders",
      "poppy:browser-sign-in": "Browse signed in with the access you approve"
    },
    "scope_hints": {
      "orders:read": { "changes": "none", "personal_data": true }
    }
  }
}
```

`scopes_supported` is optional: omitting it leaves that key out of `oauth-protected-resource` so agents read supported scopes from your OAuth issuer's server metadata instead. Setting `disabled: true` inside `oauth` keeps returning `200` with your issuer identity on both routes and adds `"disabled": true` under `auth` in `poppy.json` so agents don't offer sign-in (omit `scopes_supported` when `disabled` is `true`).

## Configuration options

You can set `config.poppy` in `config/application.rb`, assign `Rails.application.config.poppy` in `config/initializers/poppy.rb`, or load `config/poppy.yml` via `config.poppy = config_for(:poppy)`. Leaving `config.poppy` `nil` installs nothing. Options accept either symbol or string keys, and invalid values raise `ArgumentError` at boot.

| Option | Default | Description |
| --- | --- | --- |
| `organization` | *required* | `{ name:, domain:, logo_uri?: }`. `domain` is your primary hostname or IPv4 address without scheme or `:443` (include non-default ports like `"store.example:8443"`). |
| `hosts` | `[organization[:domain]]` | Exact allowed `Host` authorities. Each response rewrites `organization.domain` and `resource` to whichever host matched. |
| `enabled` | `true` | When `false`, both routes stay mounted and return a non-cacheable JSON `404`. |
| `manage_oauth_route` | `true` | Set `false` if your Rails app already serves `/.well-known/oauth-protected-resource`. The Railtie logs a boot warning if an explicit Rails route collides with it. |
| `web` | `{}` | Guest browsing by default. Accepts `browser_session_endpoint` (`https://` base URL, no trailing slash or query), `unscoped: true`, or `disabled: true` for API/agent-only services. |
| `apis` | *omitted* | Array of `{ type: "openapi" \| "mcp", url: "https://...", description: "..." }`. |
| `oauth` | *omitted* | `{ issuer: "https://...", disabled?:, scopes_supported?:, scopes?:, scope_hints?: }`. `scope_hints` maps scopes to `{ changes: "none" \| "reversible" \| "irreversible", personal_data: true \| false }`. |
| `agent` | *omitted* | `{ protocols: [{ type:, endpoint:, description:, access?: "session" \| "signed_in" }] }`. |
| `tasks` | *omitted* | `{ endpoint: "https://..." }`. |
| `extensions` | *omitted* | Map of standard or domain-prefixed extension names to arrays of `{ version:, endpoint?:, ... }` hashes (JSON-serializable values only). |
| `supported_versions` | *omitted* | Single-host map of older `major.minor` versions to same-host `https://` URLs, e.g. `{ "0.4" => "https://shop.example/poppy-0.4.json" }`. |

## Middleware ordering, Rack apps, and proxies

By default, the Railtie inserts `RailsPoppy::Middleware` at position `0` so `ActionDispatch::HostAuthorization`, `www` redirects, and `ActionDispatch::SSL` (`force_ssl`) don't return HTML `403` error pages or `301` redirects on unlisted-host probes where Poppy agents expect a JSON `404`. Make sure your load balancer or edge proxy enforces HTTPS/HSTS and preserves the incoming `Host` header, as `X-Forwarded-Host` is ignored.

If you prefer Rails host authorization, `force_ssl`, or a position-0 `Rack::Cors` middleware to run ahead of Poppy, leave `config.poppy` `nil` and insert the middleware manually before `Rack::Sendfile`:

```ruby
# config/initializers/poppy.rb (with config.poppy left nil)
Rails.application.config.middleware.insert_before Rack::Sendfile, RailsPoppy::Middleware, {
  organization: { name: "Shop", domain: "shop.example" }
}
```

In a standalone Rack app (`config.ru`), require `"rails-poppy"` and call `use RailsPoppy::Middleware, { ... }`. If your app runs under a URL prefix, forward root `/.well-known/poppy.json` and `/.well-known/oauth-protected-resource` internally at your reverse proxy rather than redirecting.

### Environment overrides and caching

At boot, two environment variables override `hosts` and `enabled`:

```sh
export POPPY_HOSTS='["shop.example","store.example:8443"]'

# or disable discovery on a staging deployment:
export POPPY_ENABLED=false
```

`POPPY_HOSTS` expects a non-empty JSON array of ASCII hostnames, and `POPPY_ENABLED` accepts `true` or `false` (case-insensitive). Malformed values log a boot warning and disable discovery so both routes return a JSON `404`.

`200` responses include `Vary: Host` and `Cache-Control: public, max-age=3600, no-transform`. Include `Host` and any non-default port in your CDN cache key, and restart workers plus purge caches after changing environment variables.

## Contributing

```sh
bundle install
bundle exec ruby -Ilib test/poppy_test.rb
gem build --strict rails-poppy.gemspec
```

Set `RAILS_VERSION` (`7.2`, `8.0`, or `8.1`) before `bundle install` to test against a specific Rails series, and set `POPPY_VECTORS` to `vectors/config-vectors.json` from [`poppy-conformance`](https://github.com/switchfrog/poppy-conformance) to run the shared config validation vectors.

## License

[MIT](https://github.com/switchfrog/rails-poppy/blob/main/LICENSE)
