# frozen_string_literal: true

require 'minitest/autorun'
require 'stringio'
require 'tmpdir'
require_relative '../lib/common/paths'
require_relative '../lib/common/clipboard'
require_relative '../lib/common/apple_script'
require_relative '../lib/common/user_input'

class PlatformShimsTest < Minitest::Test
  Tty = Struct.new(:lines) do
    def tty? = true
    def gets = lines.shift
    def noecho = yield(self)
  end

  def setup
    @bin = Dir.mktmpdir('shims')
  end

  def teardown
    FileUtils.rm_rf(@bin)
  end

  def fake(name, body = %(printf '%s\\n' "$*" > "$0.args"; cat > "$0.out"))
    path = File.join(@bin, name)
    File.write(path, "#!/bin/sh\n#{body}\n")
    File.chmod(0o755, path)
    path
  end

  def env(extra = {}) = { 'PATH' => @bin }.merge(extra)

  def copied(name) = File.read(File.join(@bin, "#{name}.out"))

  def args(name) = File.read(File.join(@bin, "#{name}.args")).chomp

  def test_which_finds_an_executable_on_path_and_skips_one_that_is_not
    path = fake('tool')
    File.write(File.join(@bin, 'plain'), '')
    assert_equal path, Paths.which('tool', env)
    assert_nil Paths.which('plain', env)
    assert_nil Paths.which('missing', env)
  end

  def test_copy_prefers_pbcopy
    fake('pbcopy')
    fake('wl-copy')
    Clipboard.copy('hello', env: env('WAYLAND_DISPLAY' => 'wayland-0'))
    assert_equal 'hello', copied('pbcopy')
    refute File.exist?(File.join(@bin, 'wl-copy.out'))
  end

  def test_copy_uses_wl_copy_under_wayland
    fake('wl-copy')
    Clipboard.copy('hello', env: env('WAYLAND_DISPLAY' => 'wayland-0'))
    assert_equal 'hello', copied('wl-copy')
  end

  def test_copy_skips_a_tool_with_no_display_and_takes_xclip_on_x
    fake('wl-copy')
    fake('xclip')
    Clipboard.copy('hello', env: env('DISPLAY' => ':0'))
    assert_equal 'hello', copied('xclip')
    assert_equal '-selection clipboard', args('xclip')
  end

  def test_copy_with_no_clipboard_prints_the_text
    fake('xclip')
    out = StringIO.new
    Clipboard.copy('hello', env: env, out: out)
    assert_equal "hello\n", out.string
  end

  def test_paste_reads_the_first_reachable_clipboard
    fake('wl-paste', 'printf pasted')
    assert_equal 'pasted', Clipboard.paste(env: env('WAYLAND_DISPLAY' => 'wayland-0'))
    assert_nil Clipboard.paste(env: env)
  end

  def test_notification_runs_osascript_when_it_is_there
    fake('osascript')
    AppleScript.notification('Title', 'Body', env: env)
    assert_equal '-e display notification "Body" with title "Title" sound name "Funk"', args('osascript')
  end

  def test_notification_without_osascript_prints_instead
    assert_output(nil, "Title: Body\n") { AppleScript.notification('Title', 'Body', env: env) }
  end

  def test_alert_without_osascript_asks_on_the_tty
    choice = nil
    capture_io { choice = AppleScript.alert('Title', 'Body', %w[Keep Drop], 'Keep', env: env, input: Tty.new(["2\n"])) }
    assert_equal 'Drop', choice
  end

  def test_alert_without_osascript_or_a_tty_takes_the_default
    choice = nil
    capture_io { choice = AppleScript.alert('Title', 'Body', %w[Keep Drop], 'Keep', env: env, input: StringIO.new) }
    assert_equal 'Keep', choice
  end

  def test_password_without_osascript_reads_the_tty
    password = nil
    capture_io { password = UserInput.get_password('Token?', env: env, input: Tty.new(["s3cret\n"])) }
    assert_equal 's3cret', password
  end
end
