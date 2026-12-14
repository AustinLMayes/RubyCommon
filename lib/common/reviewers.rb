require "yaml"
require_relative "github"

# Per-org shorthand → real-handle maps for reviewer / team references.
#
# No org data ships with the gem. Shorthands load from a YAML file, `~/.config/reviewers.yml`
# or whatever REVIEWERS_FILE points at:
#
#   some-org:
#     teams: { infra: infrastructure }   # "infra" -> "some-org/infrastructure"
#     users: { al: AlexLogin }           # "al"    -> "AlexLogin"
#
# `Reviewers.expand("infra", org: "some-org")` then returns "some-org/infrastructure". A login or
# `org/slug` that is listed passes through; anything else raises UnknownHandle.
#
# `ruby -rcommon -e 'puts Reviewers.regenerate("some-org")'` prints suggested entries from gh.
module Reviewers
  extend self

  class UnknownHandle < StandardError
    def initialize(handle, org)
      super(<<~MSG.strip)
        Unknown reviewer handle #{handle.inspect} for org #{org.inspect}.
        Not a known shorthand (#{Reviewers.path}) and not a direct match for any listed team slug or user login.
        Add it there, or refresh the suggestions:
          ruby -rcommon -e 'puts Reviewers.regenerate(#{org.inspect})'
        Otherwise check for a typo.
      MSG
    end
  end

  def path
    ENV["REVIEWERS_FILE"] || File.join(Dir.home, ".config", "reviewers.yml")
  end

  def teams(org) = table(org, "teams")

  def users(org) = table(org, "users")

  def expand(handle, org:)
    return "#{org}/#{teams(org)[handle]}" if teams(org).key?(handle)
    return users(org)[handle] if users(org).key?(handle)
    return handle if users(org).values.include?(handle)
    if handle.start_with?("#{org}/")
      return handle if teams(org).values.include?(handle.split("/", 2)[1])
    end
    raise UnknownHandle.new(handle, org)
  end

  def expand_all(handles, org:)
    handles.map { |h| expand(h, org: org) }
  end

  def table(org, kind)
    return {} unless File.exist?(path)
    (YAML.safe_load(File.read(path)) || {}).dig(org, kind) || {}
  end

  # Prints suggested YAML rows after reading teams/members from gh. Doesn't rewrite the file, so
  # hand-tuned shorthands survive. Copy only the rows you want.
  def regenerate(org)
    { org => { "teams" => build_team_shorthands(org).sort.to_h, "users" => build_user_shorthands(org).sort.to_h } }.to_yaml
  end

  def build_team_shorthands(org)
    slugs = GitHub.gh("api", "orgs/#{org}/teams", "--paginate", json: true).map { |t| t["slug"] }.sort
    result = {}
    slugs.each do |slug|
      [team_short_candidate(slug), slug].uniq.each do |candidate|
        next if result.key?(candidate)
        result[candidate] = slug
        break
      end
    end
    result
  end

  def build_user_shorthands(org)
    logins = GitHub.gh("api", "orgs/#{org}/members", "--paginate", json: true).map { |m| m["login"] }
    result = {}
    logins.sort.each do |login|
      name = GitHub.gh("api", "users/#{login}", json: true)["name"].to_s.strip
      candidate = name.empty? ? login.downcase.gsub(/\d+$/, "") : name.split(/\s+/).first.downcase
      [candidate, login.downcase].each do |c|
        next if result.key?(c)
        result[c] = login
        break
      end
    end
    result
  end

  def team_short_candidate(slug)
    return slug.split("-").first if slug.include?("-")
    return slug[0, 5] if slug.length > 8
    slug
  end
end
