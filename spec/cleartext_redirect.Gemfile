source "https://rubygems.org"

# This middleware loads on the Rack 2 / ActiveSupport 5 generation it was
# written against. An unpinned `bundle install` currently resolves
# ActiveSupport 7, which raises while parameters.rb requires
# active_support/core_ext/string.
gem "rack", "2.0.3"
gem "activesupport", "5.1.4"
gem "rspec", "3.6.0"
gem "rake", "10.5.0"

gemspec path: File.expand_path("..", __dir__)
