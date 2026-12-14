# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../lib/common/reviewers'

class ReviewersTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @was = ENV['REVIEWERS_FILE']
    ENV['REVIEWERS_FILE'] = File.join(@dir, 'reviewers.yml')
  end

  def teardown
    ENV['REVIEWERS_FILE'] = @was
    FileUtils.rm_rf(@dir)
  end

  def config
    File.write(ENV['REVIEWERS_FILE'], <<~YML)
      acme:
        teams: { dev: developers }
        users: { al: AlexLogin }
    YML
  end

  def test_shorthands_expand_from_the_file
    config
    assert_equal ['acme/developers', 'AlexLogin'], Reviewers.expand_all(%w[dev al], org: 'acme')
  end

  def test_listed_logins_and_team_paths_pass_through
    config
    assert_equal ['AlexLogin', 'acme/developers'], Reviewers.expand_all(%w[AlexLogin acme/developers], org: 'acme')
  end

  def test_unknown_handle_raises
    config
    assert_raises(Reviewers::UnknownHandle) { Reviewers.expand('nobody', org: 'acme') }
  end

  def test_no_file_means_no_shorthands
    assert_raises(Reviewers::UnknownHandle) { Reviewers.expand('dev', org: 'acme') }
  end
end
