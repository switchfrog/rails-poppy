# frozen_string_literal: true

require_relative "rails_poppy/version"
require_relative "rails_poppy/middleware"
require_relative "rails_poppy/railtie" if defined?(Rails::Railtie)
