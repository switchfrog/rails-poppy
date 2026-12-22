# rails-poppy

Publish [Poppy 1.0](https://personalagentprotocol.org/docs/1.0/spec.md) discovery from Rails 7.2 or 8.x on Ruby 3.2+.

```sh
bundle add rails-poppy
```

Inside your application class in `config/application.rb`, set your public name and domain:

```ruby
config.poppy = { organization: { name: "Shop", domain: "shop.example" } }
```

**Already serving OAuth protected resource metadata?** Add `manage_oauth_route: false` to that hash to leave your route untouched. Your response must use `resource: "https://<host>"` and list any configured `oauth.issuer` in `authorization_servers`. Your app supplies the supported scopes; the gem ignores `oauth.scopes_supported` on this route. Otherwise the gem owns both paths, even without an issuer. It warns when Rails loads an explicit conflicting route, not a wildcard or another middleware.

Restart Rails. With a local server on port 3000, substitute the domain you configured for `shop.example`:

```sh
curl -i -H 'Host: shop.example' http://127.0.0.1:3000/.well-known/poppy.json
curl -i -H 'Host: shop.example' http://127.0.0.1:3000/.well-known/oauth-protected-resource
```

The first returns 200 with `organization`, `protocol_version: "1.0"` and `web: {}` (signed-out browsing). The second returns a JSON 404 instead of a catch-all HTML page. Serve both paths over **HTTPS** in production and check your origin with the [company validator](https://personalagentprotocol.org/kit/company).

This gem publishes public metadata. It doesn't detect agents, track visitors, verify sessions, implement browser join or run an OAuth server. Never put secrets in discovery.

## Hosts and middleware order

Set `config.poppy` in your application class, or `Rails.application.config.poppy` in `config/initializers/poppy.rb`. You can also use `config.poppy = config_for(:poppy)` with `config/poppy.yml`. Leaving it `nil` installs nothing. `enabled: false` still validates the full configuration and reserves the managed paths.

The Railtie installs first, after Rails has read your initializers. On managed paths it runs before host authorization, authentication, `www` redirects and `force_ssl` (including HSTS). **Enforce HTTPS and HSTS at your edge**, preserve the original Host and list only public domains you control. For an app mounted under a prefix, proxy the two public origin-root paths internally; don't redirect to the prefix. Matching uses Rack's `PATH_INFO`, not `SCRIPT_NAME`.

If you need Rails host authorization, SSL or `Rack::Cors` registered at position 0 to run first, install manually **instead** of setting `config.poppy`:

```ruby
config.middleware.insert_before Rack::Sendfile, RailsPoppy::Middleware,
  { organization: { name: "Shop", domain: "shop.example" } }
```

This stays ahead of method overrides, conditional GET and ETags in the default stack. In a Rack stack, use `require "rails-poppy"` and `use RailsPoppy::Middleware, { ... }`. Outer middleware can override responses, e.g. return 403 before Poppy sees the host.

- `hosts` defaults to the organization domain. Supply a nonempty array like `["shop.example", "store.example:8443"]` to replace it. Use exact dotted hosts, not schemes, wildcards, trailing dots or explicit `:443`. Requests ignore case and default HTTPS port, **not** other ports. Forwarding headers are ignored. Each document names its serving host. Without an issuer each origin identifies a separate Company.
- GET and HEAD share status and headers. Successes vary by Host and cache for an hour. Include the host **and port** in the CDN key. Errors are not stored. Other methods return 405. A denied host, disabled publication or missing issuer on the metadata path returns 404.
- At boot, `POPPY_HOSTS='["shop.example","store.example:8443"]'` replaces the list, and `POPPY_ENABLED=false` overrides `enabled` (default true). Only true/false, case insensitive, and nonempty JSON arrays of ASCII hosts are accepted. Invalid overrides warn without logging their contents and disable publication. Invalid application options raise at boot. Restart workers and purge caches after changes; clients can retain cached documents for an hour.

## Existing services

Advertise only endpoints you operate. Options accept string or symbol keys. Don't supply both forms of a key: the last wins.

```ruby
config.poppy = {
  organization: { name: "Shop", domain: "shop.example", logo_uri: "https://shop.example/logo.png" },
  web: { browser_session_endpoint: "https://shop.example/join" },
  apis: [
    { type: "openapi", url: "https://shop.example/openapi.json", description: "Orders" },
    { type: "mcp", url: "https://shop.example/mcp", description: "Search products" }
  ],
  oauth: {
    issuer: "https://id.example",
    scopes_supported: %w[orders:read poppy:browser-sign-in],
    scopes: { "orders:read" => "Read orders", "poppy:browser-sign-in" => "Browse signed in" },
    scope_hints: { "orders:read" => { changes: "none", personal_data: true } }
  },
  agent: { protocols: [
    { type: "poppy", endpoint: "https://shop.example/chat", description: "Order help", access: "session" }
  ] },
  tasks: { endpoint: "https://shop.example/tasks" },
  extensions: { "shop.example/gift-wrap" => [{ version: "1", endpoint: "https://shop.example/wrap" }] }
}
```

- `oauth` publishes one issuer in [RFC 9728](https://www.rfc-editor.org/rfc/rfc9728) metadata, with `resource` exactly `https://<host>` and optional nonempty `scopes_supported`. The issuer must list each origin in its own `protected_resources`. Discovery's `auth` contains the issuer and optional `disabled`, `scopes` and `scope_hints`. Allowed changes: `none`, `reversible`, `irreversible`. Setting `oauth.disabled` keeps issuer identity but turns off sign-in. Agent access `signed_in` and mediated sign-in require an enabled issuer.
- Use fragment-free HTTPS URLs. Issuer and browser join URLs must not have queries. Use a join endpoint without a trailing slash; agents append `/authorize`. With sign-in, support `poppy:browser-sign-in`. If that grants full account access, set `web.unscoped: true` and describe it explicitly. To request no browsing use `web: { disabled: true }` with an agent or APIs and no join endpoint.
- For another protocol document, use e.g. `supported_versions: { "0.4" => "https://shop.example/older.json" }` with one matching host. Serve that file yourself. A `POPPY_HOSTS` override that changes this host disables discovery with a conflict warning.
- `browser-control` and `operations` with a browser endpoint require browser join. URLs are published as given, including trailing slashes. Custom extensions use domain-prefixed names and arrays of version entries. Use only JSON values (including finite numbers), not Ruby objects: custom fields are public and you're responsible for their serialization and semantics.

## Development and release

Run `bundle install`, `bundle exec ruby -Ilib test/poppy_test.rb` and `gem build --strict rails-poppy.gemspec`. Set `RAILS_VERSION` to 7.2, 8.0 or 8.1 for both Bundler commands. To include the shared [configuration cases](https://github.com/switchfrog/poppy-conformance), set `POPPY_VECTORS` to the path of `vectors/config-vectors.json`.

In the standalone repository, protect the `rubygems` environment and register `release.yml` for that environment and repository on RubyGems as a trusted publisher. For a pending first publication set `RUBYGEMS_OWNER_ID` to the numeric account ID as a GitHub Actions variable (not a secret). It's optional after first publication. Push a reviewed tag matching `v<gem version>`. The workflow tests, checks the version and publishes via OIDC without a stored API key.

[MIT license](https://github.com/switchfrog/rails-poppy/blob/main/LICENSE)
