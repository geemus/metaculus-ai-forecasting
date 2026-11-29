# frozen_string_literal: true

require 'json'

# Active tournaments. Single source of truth is tournaments.json, which
# tournament.yml also reads directly to query open questions.
module Tournaments
  PATH = File.expand_path('../tournaments.json', __dir__)
  ACTIVE = JSON.parse(File.read(PATH)).freeze
end
