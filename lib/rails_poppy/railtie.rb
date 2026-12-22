# frozen_string_literal: true

module RailsPoppy
  class Railtie < Rails::Railtie
    config.poppy = nil

    initializer "rails_poppy.middleware", after: :load_config_initializers, before: :build_middleware_stack do |app|
      next unless app.config.poppy

      settings = Configuration.new(app.config.poppy)
      app.middleware.insert_before 0, Middleware, settings
      next unless settings.manage_oauth_route

      # Rails draws routes after the after_initialize hook, sometimes lazily.
      app.config.after_routes_loaded do |application|
        collision = application.routes.routes.any? do |route|
          route.path.spec.to_s.delete_suffix("(.:format)") == Middleware::RESOURCE
        end
        if collision
          Rails.logger.warn "rails-poppy: shadowing #{Middleware::RESOURCE}; set manage_oauth_route: false to keep the application route"
        end
      end
    end
  end
end
