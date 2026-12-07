# frozen_string_literal: true

require "test_helper"
require "rbconfig"
require "timeout"

class ManagerTest < Minitest::Test
  include TestHelper

  # A program that runs its manager (blocking) until it is told to stop.
  PROGRAM = <<~RUBY
    require "openrtm"

    class Ticker < OpenRTM::DataFlowComponentBase
      def on_activated(_ec_id)
        $stdout.puts "activated"
        $stdout.flush
        RTC::RTC_OK
      end

      def on_finalize
        $stdout.puts "finalized"
        $stdout.flush
        RTC::RTC_OK
      end
    end

    manager = OpenRTM::Manager.init(%w[#{MANAGER_OPTIONS.join(' ')}] + ["-o", "manager.components.preactivation:ticker0"])
    manager.module_init do |m|
      m.register_factory({ "implementation_id" => "Ticker", "type_name" => "Ticker" }, Ticker)
      m.create_component("Ticker?instance_name=ticker0")
    end
    manager.activate
    case ARGV[0]
    when "block"
      $stdout.puts "ready"
      $stdout.flush
      manager.run
    when "terminate"
      Thread.new { sleep 0.5; manager.terminate }
      manager.run
    when "leave" then manager.run(block: false)
    end
    $stdout.puts "stopped"
  RUBY

  def run_program(mode, signal: nil)
    lib = File.expand_path("../lib", __dir__)
    out = +""
    IO.popen([RbConfig.ruby, "-I#{lib}", "-e", PROGRAM, mode], err: %i[child out]) do |io|
      Timeout.timeout(20) do
        if signal
          until (line = io.gets).nil? || line == "ready\n"
            out << line
          end
          sleep 0.5 # into run
          Process.kill(signal, io.pid)
        end
        out << io.read
      end
    end
    [out, $?]
  end

  def test_terminate_from_another_thread
    out, status = run_program("terminate")
    assert status.success?, out
    assert_equal "activated\nfinalized\nstopped\n", out
  end

  def test_interrupt_stops_a_blocking_run
    out, status = run_program("block", signal: "INT")
    assert status.success?, out
    assert_equal "activated\nfinalized\nstopped\n", out
  end

  def test_sigterm_stops_a_blocking_run
    out, status = run_program("block", signal: "TERM")
    assert_equal "TERM", Signal.signame(status.termsig.to_i), out
    assert_equal "activated\nfinalized\n", out
  end

  def test_running_manager_stops_at_exit
    out, status = run_program("leave")
    assert status.success?, out
    assert_match(/stopped\nfinalized\n\z/, out)
  end
end
