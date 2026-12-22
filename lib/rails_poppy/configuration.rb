# frozen_string_literal: true

require "active_support/core_ext/hash/keys"
require "ipaddr"
require "json"
require "uri"

module RailsPoppy
  class Configuration
    attr_reader :discovery, :resources, :manage_oauth_route

    def initialize(options, env: ENV)
      @discovery = {}
      @resources = {}
      # OrderedOptions re-symbolizes string keys unless we start with a plain Hash.
      config = object("config", options).to_h.deep_stringify_keys
      validate_keys("config", config, %w[enabled hosts manage_oauth_route protocol_version organization
                                        supported_versions web apis agent tasks extensions oauth])
      @manage_oauth_route = boolean("manage_oauth_route", config.fetch("manage_oauth_route", true))
      enabled = boolean("enabled", config.fetch("enabled", true))
      organization = object("organization", config["organization"], %w[name domain logo_uri])
      text("organization.name", organization["name"])
      https("organization.logo_uri", organization["logo_uri"]) if organization.key?("logo_uri")
      domain = authority("organization.domain", organization["domain"])
      hosts = config.key?("hosts") ? host_list(config["hosts"]) : [domain]
      metadata = oauth_metadata(config["oauth"]) if config.key?("oauth")
      document = discovery_document(config, hosts)
      if env.key?("POPPY_HOSTS")
        hosts = override_hosts(env["POPPY_HOSTS"], hosts, document["supported_versions"])
      end
      enabled = override_enabled(env["POPPY_ENABLED"]) if env.key?("POPPY_ENABLED")
      hosts = [] unless enabled
      hosts.each do |host|
        publish(@discovery, host, document.merge("organization" => organization.merge("domain" => host)))
        publish(@resources, host, metadata.merge("resource" => "https://#{host}")) if metadata && @manage_oauth_route
      end
      @discovery.freeze
      @resources.freeze
    end

    private

    def publish(documents, host, document)
      body = JSON.generate(document).freeze
      documents[host] = body
      documents["#{host}:443"] = body unless host.include?(":")
    end

    def override_hosts(value, configured, versions)
      raise ArgumentError unless value.is_a?(String) && value.ascii_only?
      # Older Ruby JSON accepts comments and silently drops unknown escape backslashes.
      raise ArgumentError if value.match?(%r{/|\\(?!u[0-9a-fA-F]{4})})
      hosts = host_list(JSON.parse(value, allow_duplicate_key: false))
      if versions&.any? && hosts != configured
        warn "rails-poppy: POPPY_HOSTS conflicts with supported_versions; discovery disabled"
        return []
      end
      hosts
    rescue JSON::ParserError, ArgumentError, EncodingError
      warn "rails-poppy: invalid POPPY_HOSTS; discovery disabled"
      []
    end

    def override_enabled(value)
      flag = value.downcase(:ascii) if value.is_a?(String) && value.ascii_only?
      case flag
      when "true" then true
      when "false" then false
      else
        warn "rails-poppy: invalid POPPY_ENABLED; discovery disabled"
        false
      end
    end

    def host_list(value)
      list("hosts", value).map.with_index { |host, i| authority("hosts[#{i}]", host) }.uniq
    end

    def authority(path, value)
      host = text(path, value).downcase(:ascii)
      name, separator, port = host.partition(":")
      valid = name.bytesize <= 253 && name.include?(".") &&
        name.split(".", -1).all? { |label| /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/.match?(label) }
      # URL clients interpret numeric suffixes as IPv4, including shortened and octal forms.
      if valid && name.match?(/\.(?:\d+|0x[0-9a-f]*)\z/)
        valid = !IPAddr.new(name).to_i.zero?
      end
      unless separator.empty?
        valid &&= port.match?(/\A[1-9]\d{0,4}\z/) && port.to_i <= 65_535 && port != "443"
      end
      raise ArgumentError, "#{path}: Expected a dotted host with an optional non-default port" unless valid

      host
    rescue IPAddr::Error
      raise ArgumentError, "#{path}: Expected a canonical IPv4 address", cause: nil
    end

    def https(path, value, base: false)
      invalid = "#{path}: Expected an HTTPS URL"
      # URI.parse tolerates whitespace, controls and backslashes in queries.
      raise ArgumentError, invalid unless value.is_a?(String) && !value.match?(/[[:space:][:cntrl:]\\\uFEFF]/)
      # URI normalizes away an explicit :443, empty ports and leading zeroes.
      raw_host = value[%r{\Ahttps://([^/?#]+)}, 1]
      raise ArgumentError, invalid unless raw_host
      host = authority(path, raw_host)
      url = URI.parse(value)
      raise ArgumentError, "#{path}: Unexpected URL fragment or query" if url.fragment || (base && url.query)

      host
    rescue URI::Error
      raise ArgumentError, invalid, cause: nil
    end

    def discovery_document(config, hosts)
      doc = config.slice("apis", "agent", "tasks", "extensions", "supported_versions")
      version = config.fetch("protocol_version", "1.0")
      raise ArgumentError, "protocol_version: Expected 1.0" unless version == "1.0"

      doc["protocol_version"] = version
      doc["web"] = config.fetch("web", {})
      validate_channels(doc)
      oauth = config["oauth"]
      doc["auth"] = oauth.except("scopes_supported") if oauth
      sign_in = oauth && !oauth["disabled"]
      validate_agent(doc["agent"], sign_in) if doc.key?("agent")
      validate_extensions(doc["extensions"], sign_in, doc["web"]["browser_session_endpoint"]) if doc.key?("extensions")
      if doc.key?("tasks")
        tasks = object("tasks", doc["tasks"], %w[endpoint])
        https("tasks.endpoint", tasks["endpoint"])
      end
      object("supported_versions", doc.fetch("supported_versions", {})).each do |other, url|
        unless other.match?(/\A\d+\.\d+\z/) && other != version
          raise ArgumentError, "supported_versions: Expected another major.minor version"
        end
        unless hosts == [https("supported_versions", url)]
          raise ArgumentError, "supported_versions: Links must use the serving host"
        end
      end
      doc
    end

    def validate_channels(doc)
      web = object("web", doc["web"], %w[disabled unscoped browser_session_endpoint])
      disabled = boolean("web.disabled", web.fetch("disabled", false))
      join = web.key?("browser_session_endpoint")
      https("web.browser_session_endpoint", web["browser_session_endpoint"], base: true) if join
      raise ArgumentError, "web.disabled: Cannot join disabled web" if disabled && join
      if boolean("web.unscoped", web.fetch("unscoped", false)) && !join
        raise ArgumentError, "web.unscoped: Requires browser join"
      end

      apis = doc.fetch("apis", [])
      raise ArgumentError, "apis: Expected an array" unless apis.is_a?(Array)
      apis.each_with_index do |api, i|
        path = "apis[#{i}]"
        object(path, api, %w[type description url])
        raise ArgumentError, "#{path}.type: Expected openapi or mcp" unless %w[openapi mcp].include?(api["type"])
        text("#{path}.description", api["description"])
        https("#{path}.url", api["url"])
      end
      raise ArgumentError, "web.disabled: Requires APIs or an agent" if disabled && apis.empty? && !doc.key?("agent")
    end

    def oauth_metadata(oauth)
      object("oauth", oauth, %w[issuer disabled scopes scopes_supported scope_hints])
      https("oauth.issuer", oauth["issuer"], base: true)
      boolean("oauth.disabled", oauth.fetch("disabled", false))
      object("oauth.scopes", oauth.fetch("scopes", {})).each do |name, description|
        scope("oauth.scopes", name)
        text("oauth.scopes", description)
      end
      object("oauth.scope_hints", oauth.fetch("scope_hints", {})).each do |name, hint|
        scope("oauth.scope_hints", name)
        object("oauth.scope_hints", hint, %w[changes personal_data])
        boolean("oauth.scope_hints.personal_data", hint["personal_data"])
        unless %w[none reversible irreversible].include?(hint["changes"])
          raise ArgumentError, "oauth.scope_hints.changes: Expected none, reversible or irreversible"
        end
      end
      metadata = { "authorization_servers" => [oauth["issuer"]] }
      scopes = oauth.fetch("scopes_supported", [])
      raise ArgumentError, "oauth.scopes_supported: Expected an array" unless scopes.is_a?(Array)
      scopes.each { |name| scope("oauth.scopes_supported", name) }
      metadata["scopes_supported"] = scopes unless scopes.empty?
      metadata
    end

    def validate_agent(agent, sign_in)
      object("agent", agent, %w[protocols])
      list("agent.protocols", agent["protocols"]).each_with_index do |protocol, i|
        path = "agent.protocols[#{i}]"
        object(path, protocol, %w[type description endpoint access])
        text("#{path}.type", protocol["type"])
        text("#{path}.description", protocol["description"])
        https("#{path}.endpoint", protocol["endpoint"])
        next unless protocol.key?("access")

        unless protocol["type"] == "poppy" && %w[session signed_in].include?(protocol["access"])
          raise ArgumentError, "#{path}.access: Invalid agent access"
        end
        raise ArgumentError, "#{path}.access: Requires sign-in" if protocol["access"] == "signed_in" && !sign_in
      end
    end

    STANDARD = %w[browser-control disclosures links mediated-sign-in operations ucp].freeze
    RESERVED = %w[grant_type scope client_id client_secret client_assertion client_assertion_type
                  resource sign_in_id one_time_code].freeze
    private_constant :STANDARD, :RESERVED

    def validate_extensions(extensions, sign_in, join)
      object("extensions", extensions).each do |name, entries|
        unless STANDARD.include?(name)
          domain, suffix = name.split("/", 2)
          unless suffix&.match?(/\A[^[:space:]\uFEFF]+\z/) && !domain.include?(":")
            raise ArgumentError, "extensions: Expected domain/extension"
          end
          authority("extensions", domain)
        end
        list("extensions", entries).each_with_index do |entry, i|
          path = "extensions[#{i}]"
          object(path, entry)
          version = text("#{path}.version", entry["version"])
          https("#{path}.endpoint", entry["endpoint"]) if entry.key?("endpoint")
          if !join && (name == "browser-control" || (name == "operations" && entry.key?("endpoint")))
            raise ArgumentError, "extensions: Browser access requires web.browser_session_endpoint"
          end
          next unless name == "mediated-sign-in"

          raise ArgumentError, "extensions.mediated-sign-in: Requires an enabled issuer" unless sign_in
          validate_mediated(entry) if version == "1"
        end
      end
    end

    def validate_mediated(entry)
      path = "extensions.mediated-sign-in"
      list("#{path}.scopes", entry["scopes"]).each { |name| scope("#{path}.scopes", name) }
      names = list("#{path}.fields", entry["fields"]).map.with_index do |field, i|
        key = "#{path}.fields[#{i}]"
        object(key, field, %w[name label secret])
        name = text("#{key}.name", field["name"])
        if RESERVED.include?(name) || name.match?(/\A[[:space:]\uFEFF]|[[:space:]\uFEFF]\z/)
          raise ArgumentError, "#{key}.name: Reserved or padded field name"
        end
        text("#{key}.label", field["label"])
        boolean("#{key}.secret", field["secret"])
        name
      end
      raise ArgumentError, "#{path}.fields: Duplicate field name" unless names.uniq == names
    end

    def validate_keys(path, value, keys)
      raise ArgumentError, "#{path}: Unknown key; expected #{keys.join(', ')}" unless (value.keys - keys).empty?
    end

    def object(path, value, keys = nil)
      raise ArgumentError, "#{path}: Expected a hash" unless value.is_a?(Hash)
      validate_keys(path, value, keys) if keys
      value
    end

    def list(path, value)
      raise ArgumentError, "#{path}: Expected a nonempty array" unless value.is_a?(Array) && !value.empty?
      value
    end

    def text(path, value)
      raise ArgumentError, "#{path}: Expected nonblank text" unless value.is_a?(String) && value.match?(/[^[:space:]\uFEFF]/)
      value
    end

    def boolean(path, value)
      raise ArgumentError, "#{path}: Expected true or false" unless value == true || value == false
      value
    end

    def scope(path, value)
      raise ArgumentError, "#{path}: Invalid OAuth scope" unless text(path, value).match?(/\A[\x21\x23-\x5b\x5d-\x7e]+\z/)
    end
  end
end
