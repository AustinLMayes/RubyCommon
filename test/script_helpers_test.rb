# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/common/secrets"

class ScriptHelpersTest < Minitest::Test
  OK = Struct.new(:ok) { def success? = ok }

  def setup
    @home = Dir.mktmpdir
    @env = ENV.to_h.slice("HOME", "PROBE_KEY")
    ENV["HOME"] = @home
    ENV.delete("PROBE_KEY")
  end

  def teardown
    Command.runner = nil
    %w[HOME PROBE_KEY].each { |k| ENV[k] = @env[k] }
    FileUtils.rm_rf(@home)
  end

  def extra(text) = File.write(File.join(@home, ".extra"), text)

  def curl(*responses)
    calls = []
    Command.runner = lambda do |argv, **_|
      calls << argv
      out, ok = responses.shift
      Command::Result.new(out, "", OK.new(ok != false), false)
    end
    calls
  end

  def test_extra_prefers_the_environment
    extra("export PROBE_KEY=from-file\n")
    ENV["PROBE_KEY"] = "from-env"
    assert_equal "from-env", Secrets.extra("PROBE_KEY")
  end

  def test_extra_sources_the_file_so_quoted_and_computed_exports_resolve
    extra(%(export PROBE_KEY="a b=c$(printf %s -d)"\necho noise\n))
    assert_equal "a b=c-d", Secrets.extra("PROBE_KEY")
  end

  def test_extra_is_nil_when_unset_empty_or_missing
    assert_nil Secrets.extra("PROBE_KEY")
    extra("export PROBE_KEY=\n")
    assert_nil Secrets.extra("PROBE_KEY")
  end

  def test_extra_env_has_every_export
    extra("export OVH_A=1\nexport OVH_B=2\n")
    assert_equal %w[1 2], Secrets.extra_env.values_at("OVH_A", "OVH_B")
  end
end
