# frozen_string_literal: true

require "rails"
require "action_controller/railtie"
require "rails-poppy"
require "rack/deflater"
require "minitest/autorun"
require "tmpdir"

class DiscoveryApp < Rails::Application
  LOG = StringIO.new

  config.eager_load = false
  config.enable_reloading = false
  config.secret_key_base = SecureRandom.hex(64)
  config.hosts = ["shop.example"]
  config.logger = Logger.new(LOG)
  config.middleware.use Rack::Deflater
end

Dir.mktmpdir do |root|
  DiscoveryApp.config.root = root
  FileUtils.mkdir_p("#{root}/config/initializers")
  File.write("#{root}/config/poppy.yml", "shared:\n  organization:\n    name: Shop\n    domain: shop.example\n")
  File.write("#{root}/config/initializers/poppy.rb", <<~RUBY)
    Rails.application.config.poppy = Rails.application.config_for(:poppy)
  RUBY
  File.write("#{root}/config/routes.rb", <<~RUBY)
    Rails.application.routes.draw do
      get "/.well-known/oauth-protected-resource", to: ->(_) { [200, {}, ["app"]] }
      match "*path", to: ->(_) { [200, { "content-type" => "text/html" }, ["SPA"]] }, via: :all
    end
  RUBY
  DiscoveryApp.initialize!
  DiscoveryApp.routes.routes
end

class PoppyTest < Minitest::Test
  POPPY = "/.well-known/poppy.json"
  RESOURCE = "/.well-known/oauth-protected-resource"
  SHOP = { organization: { name: "Café", domain: "shop.example" } }
  ISSUER = "https://id.example/tenant"
  AGENT = { type: "poppy", description: "Help", endpoint: "https://shop.example/chat" }
  PIN = { name: "pin", label: "PIN", secret: true }
  MEDIATED = { version: "1", scopes: ["read"], fields: [PIN] }

  def rack(env: {}, **options)
    app = ->(_) { [200, { "content-type" => "text/plain" }, ["app"]] }
    Rack::MockRequest.new(RailsPoppy::Middleware.new(app, SHOP.merge(options), env: env))
  end

  def get(client, path = POPPY, host = "shop.example")
    client.get(path, "HTTP_HOST" => host)
  end

  if ENV["POPPY_VECTORS"]
    JSON.parse(File.read(ENV.fetch("POPPY_VECTORS"))).fetch("vectors").each do |vector|
      define_method("test_vector_#{vector.fetch("id")}") do
        options = vector.fetch("config")
        if vector.fetch("valid")
          assert RailsPoppy::Configuration.new(options, env: {}).discovery.any?
        else
          assert_raises(ArgumentError) { RailsPoppy::Configuration.new(options, env: {}) }
        end
      end
    end
  end

  def test_railtie_handles_only_the_two_paths_before_host_authorization_and_catch_all
    client = Rack::MockRequest.new(DiscoveryApp)
    assert_includes DiscoveryApp::LOG.string, "manage_oauth_route: false"
    assert_equal "SPA", get(client, "/other").body
    assert_equal "SPA", get(client, "#{POPPY}/").body
    assert_equal 403, get(client, "/other", "preview.example").status
    assert_equal "Shop", JSON.parse(get(client, POPPY).body).dig("organization", "name")
    [get(client, RESOURCE), get(client, POPPY, "preview.example")].each do |response|
      assert_equal 404, response.status
      assert_includes response["cache-control"], "no-store"
      assert_equal "not_found", JSON.parse(response.body)["error"]
    end
  end

  def test_nested_ordered_options
    options = ActiveSupport::OrderedOptions.new
    options.organization = ActiveSupport::OrderedOptions.new
    options.organization.name = "Shop"
    options.organization.domain = "shop.example"
    client = Rack::MockRequest.new(RailsPoppy::Middleware.new(nil, options, env: {}))
    assert_equal "Shop", JSON.parse(get(client).body).dig("organization", "name")
  end

  def test_nosniff_on_every_managed_response
    client = rack
    [get(client), get(client, RESOURCE), client.post(POPPY)].each do |response|
      assert_equal "nosniff", response["x-content-type-options"]
    end
  end

  def test_head_matches_get_even_when_deflater_wraps_rails
    client = Rack::MockRequest.new(Rack::Deflater.new(DiscoveryApp))
    [POPPY, RESOURCE].each do |path|
      headers = { "HTTP_HOST" => "shop.example", "HTTP_ACCEPT_ENCODING" => "gzip" }
      response = client.get(path, headers)
      head = client.head(path, headers)
      assert_equal response.status, head.status
      assert_equal response.headers, head.headers
      assert_equal response.body.bytesize.to_s, head["content-length"]
      assert_empty head.body
    end
  end

  def test_methods_and_app_owned_route
    [POPPY, RESOURCE].each do |path|
      response = rack.post(path, "HTTP_HOST" => "shop.example")
      assert_equal 405, response.status
      assert_equal "GET, HEAD", response["allow"]
      assert_includes response["cache-control"], "no-store"
    end
    client = rack(manage_oauth_route: false, oauth: { issuer: ISSUER })
    assert_equal "app", client.get(RESOURCE).body
    assert_equal "app", client.post(RESOURCE).body
  end

  def test_raw_host_is_an_exact_authority_not_a_forwarding_hint
    client = rack(hosts: %w[SHOP.example shop.example:8443], oauth: { issuer: ISSUER })
    %w[SHOP.EXAMPLE:443 shop.example:8443].each do |host|
      domain = host.downcase.delete_suffix(":443")
      response = client.get(POPPY, "HTTP_HOST" => host, "HTTP_X_FORWARDED_HOST" => "evil.example")
      assert_equal domain, JSON.parse(response.body).dig("organization", "domain")
      assert_equal "Host", response["vary"]
      resource = get(client, RESOURCE, host)
      assert_equal "https://#{domain}", JSON.parse(resource.body)["resource"]
      assert_equal "Host", resource["vary"]
    end
    [nil, "shop.example:8443:443", "shop.example:0443", "shop.example.", "other.example"].each do |host|
      response = client.get(POPPY, "HTTP_HOST" => host, "HTTP_X_FORWARDED_HOST" => "shop.example")
      assert_equal 404, response.status
    end
  end

  def test_environment_replaces_hosts_and_enabled_at_startup
    client = rack(enabled: false, env: { "POPPY_ENABLED" => "TRUE", "POPPY_HOSTS" => '["other.example"]' })
    assert_equal 404, get(client).status
    assert_equal 200, get(client, POPPY, "other.example").status
    assert_equal 404, get(rack(env: { "POPPY_ENABLED" => "false" })).status
    %w[POPPY_ENABLED POPPY_HOSTS].each do |key|
      _, warnings = capture_io { assert_equal 404, get(rack(env: { key => "sensitive" })).status }
      assert_includes warnings, key
      refute_includes warnings, "sensitive"
    end
  end

  def test_invalid_json_never_expands_the_allowlist
    ['["preview\shop.example"]', '["previewshop.example"] /* not JSON */', '[]'].each do |hosts|
      _, warning = capture_io do
        client = rack(env: { "POPPY_HOSTS" => hosts })
        assert_equal 404, get(client, POPPY, "previewshop.example").status
        assert_equal 404, get(client).status
      end
      assert_includes warning, "POPPY_HOSTS"
    end
  end

  def test_invalid_environment_values_disable_discovery_without_leaking_input
    %w[POPPY_ENABLED POPPY_HOSTS].each do |key|
      [nil, "\xff", "sensitive".encode("UTF-16LE"), '{"sensitive":1,"sensitive":2}'].each do |value|
        _, warnings = capture_io { assert_equal 404, get(rack(env: { key => value })).status }
        assert_equal "rails-poppy: invalid #{key}; discovery disabled\n", warnings
      end
    end
  end

  def test_conflicting_hosts_have_a_distinct_warning
    _, warnings = capture_io do
      client = rack(env: { "POPPY_HOSTS" => '["other.example"]' },
                    supported_versions: { "0.4" => "https://shop.example/old" })
      assert_equal 404, get(client).status
      assert_equal 404, get(client, POPPY, "other.example").status
    end
    assert_includes warnings, "POPPY_HOSTS conflicts with supported_versions"
  end

  def test_full_document_and_metadata_separate_auth_from_oauth
    options = {
      web: { browser_session_endpoint: "https://shop.example/join", unscoped: true },
      apis: [{ type: "mcp", description: "Search", url: "https://shop.example/mcp" }],
      agent: { protocols: [AGENT.merge(access: "signed_in")] },
      extensions: { "shop.example/orders" => [{ version: "1", endpoint: "https://shop.example/orders" }] },
      supported_versions: { "0.4" => "https://shop.example/old.json" },
      tasks: { endpoint: "https://shop.example/tasks" }
    }
    auth = { issuer: ISSUER, scopes: { read: "Read orders" },
             scope_hints: { read: { changes: "none", personal_data: true } } }
    scopes = %w[read poppy:browser-sign-in]
    client = rack(**options, oauth: auth.merge(scopes_supported: scopes))
    expected = SHOP.merge(options, auth: auth, protocol_version: "1.0")
    assert_equal expected.deep_stringify_keys, JSON.parse(get(client).body)
    metadata = { resource: "https://shop.example", authorization_servers: [ISSUER], scopes_supported: scopes }
    assert_equal metadata.deep_stringify_keys, JSON.parse(get(client, RESOURCE).body)
  end

  def test_disabled_auth_keeps_issuer_and_omits_empty_scope_list
    client = rack(oauth: { issuer: ISSUER, disabled: true, scopes_supported: [] })
    assert_equal({ "issuer" => ISSUER, "disabled" => true }, JSON.parse(get(client).body)["auth"])
    assert_equal({ "resource" => "https://shop.example", "authorization_servers" => [ISSUER] },
                 JSON.parse(get(client, RESOURCE).body))
  end

  def test_agent_can_replace_web
    client = rack(web: { disabled: true }, agent: { protocols: [AGENT] })
    assert_equal true, JSON.parse(get(client).body).dig("web", "disabled")
  end

  def test_invalid_discovery_fails_at_startup
    [
      { hosts: [] }, { hosts: ["999.999.999.999"] }, { hosts: ["0177.0.0.1"] },
      { hosts: ["0.0.0.0"] }, { hosts: ["shop.example:8443:443"] },
      { oauth: { issuer: "https://id.example:443" } }, { oauth: { issuer: "https://id.example?" } },
      { oauth: { issuer: ISSUER, scopes_supported: ["read all"] } },
      { oauth: { issuer: ISSUER, scope_hints: { read: { changes: "none" } } } },
      { web: nil }, { web: { disabled: true } }, { web: { unscoped: true } },
      { apis: [{ type: "mcp", url: "https://shop.example/mcp#x", description: "Search" }] },
      { tasks: { endpoint: "http://shop.example/tasks" } },
      { agent: { protocols: [AGENT.merge(access: "signed_in")] } },
      { extensions: { "mediated-sign-in" => [MEDIATED] }, oauth: { issuer: ISSUER, disabled: true } },
      { extensions: { "custom" => [{ version: "1" }] } },
      { supported_versions: { "0.4" => "https://other.example/poppy.json" } }
    ].each do |options|
      assert_raises(ArgumentError, options.inspect) { rack(**options) }
    end
  end

  def test_mediated_sign_in
    client = rack(oauth: { issuer: ISSUER }, extensions: { "mediated-sign-in" => [MEDIATED] })
    assert_equal [MEDIATED.deep_stringify_keys], JSON.parse(get(client).body).dig("extensions", "mediated-sign-in")
    [
      { scopes: [] }, { scopes: ["read all"] }, { fields: [] },
      { fields: [PIN, PIN] }, { fields: [PIN.merge(name: "client_secret")] },
      { fields: [PIN.merge(name: "\u00a0client_secret ")] }, { fields: [PIN.merge(name: "")] },
      { fields: [PIN.merge(label: "\ufeff")] }, { fields: [PIN.merge(secret: 1)] },
      { fields: [PIN.merge(unexpected: true)] }
    ].each do |changes|
      error = assert_raises(ArgumentError, changes.inspect) do
        rack(oauth: { issuer: ISSUER }, extensions: { "mediated-sign-in" => [MEDIATED.merge(changes)] })
      end
      assert_includes error.message, "extensions.mediated-sign-in"
    end
  end

  def test_browser_extensions_require_join_only_for_browser_access
    operations = { version: "1", endpoint: "https://shop.example/operations" }
    [{ operations: [operations] }, { "browser-control" => [{ version: "1" }] }].each do |extensions|
      error = assert_raises(ArgumentError) { rack(extensions: extensions) }
      assert_includes error.message, "web.browser_session_endpoint"
      client = rack(extensions: extensions, web: { browser_session_endpoint: "https://shop.example/join" })
      assert_equal 200, get(client).status
    end
    assert_equal 200, get(rack(extensions: { operations: [{ version: "1" }] })).status
  end

  def test_boot_errors_identify_fields_without_printing_values
    api = { type: "mcp", url: "https://shop.example/api" }
    cases = [
      ["config", { sensitive: true }],
      ["organization", { organization: nil }],
      ["organization.domain", { organization: { name: "Shop" } }],
      ["organization.name", { organization: { name: "\ufeff", domain: "shop.example" } }],
      ["web", { web: { sensitive: true } }],
      ["apis[0].description", { apis: [api] }],
      ["oauth.issuer", { oauth: {} }],
      ["oauth.scopes", { oauth: { issuer: ISSUER, scopes: { "read all" => "Text" } } }],
      ["oauth.scopes", { oauth: { issuer: ISSUER, scopes: { read: " " } } }],
      ["oauth.scope_hints", { oauth: { issuer: ISSUER, scope_hints: { "read all" => { changes: "none", personal_data: true } } } }],
      ["oauth.scope_hints.changes", { oauth: { issuer: ISSUER, scope_hints: { read: { changes: "sensitive", personal_data: false } } } }],
      ["agent.protocols[0].access", { agent: { protocols: [AGENT.merge(access: "sensitive")] } }],
      ["agent.protocols[0].endpoint", { agent: { protocols: [AGENT.merge(endpoint: "http://sensitive.example")] } }],
      ["extensions", { extensions: { "shop.example/a\u00a0b" => [{ version: "1" }] } }],
      ["extensions[0].version", { extensions: { links: [{ version: "" }] } }],
      ["extensions[0].endpoint", { extensions: { links: [{ version: "1", endpoint: "http://sensitive.example" }] } }],
      ["supported_versions", { supported_versions: { "1" => "https://shop.example/other" } }],
      ["supported_versions", { supported_versions: { "1.0" => "https://shop.example/other" } }]
    ]
    cases.each do |path, options|
      error = assert_raises(ArgumentError, path) { rack(**options) }
      assert_includes error.message, "#{path}:"
      refute_includes error.message, "sensitive"
    end
    ["http://sensitive.example", "HTTPS://sensitive.example", "https://shop.example/%xx",
     "https://shop.example/?q=bad\\query", "https://shop.example/?q=\t"].each do |url|
      error = assert_raises(ArgumentError) { rack(tasks: { endpoint: url }) }
      assert_equal "tasks.endpoint: Expected an HTTPS URL", error.message
    end
  end
end
