# frozen_string_literal: true

require "test_helper"
require "stringio"

EXAMPLES = File.expand_path("../examples", __dir__)
%w[ConsoleIn ConsoleOut SeqIn SeqOut SimpleService/MyServiceProvider SimpleService/MyServiceConsumer].each do |f|
  require File.join(EXAMPLES, "#{f}.rb")
end

# The examples, connected in one process.
class ExamplesTest < Minitest::Test
  include TestHelper

  PRECONNECT = (["ConsoleIn0.out?port=ConsoleOut0.in",
                 "MyServiceProvider0.MyService?port=MyServiceConsumer0.MyService"] +
                SeqOut::PORTS.keys.map { |p| "SeqOut0.#{p}?port=SeqIn0.#{p}" }).join(",")

  COMPONENTS = {}
  MANAGER = TestHelper.start_manager(["-o", "manager.components.preconnect:#{PRECONNECT}"]) do |m|
    [ConsoleIn, ConsoleOut, SeqIn, SeqOut, MyServiceProvider, MyServiceConsumer].each do |klass|
      m.register_factory(klass::SPEC, klass)
      COMPONENTS[klass] = m.create_component(klass::SPEC["implementation_id"])
    end
  end

  # Runs on_execute of the component once, on this thread, with stdin and
  # what it prints.
  def execute(klass, input = "")
    out, = capture_io do
      $stdin = StringIO.new(input)
      assert_equal RTC::RTC_OK, COMPONENTS[klass].on_execute(0)
    ensure
      $stdin = STDIN
    end
    out
  end

  def test_console
    assert_match(/Sending to subscriber: 42/, execute(ConsoleIn, "42\n"))
    assert wait_until { COMPONENTS[ConsoleOut].instance_variable_get(:@in).new? }
    assert_match(/\AReceived: 42 \(TimeStamp: \d+\[s\] \d+\[ns\]\)/, execute(ConsoleOut))
    assert_match(/Not a number: x/, execute(ConsoleIn, "x\n"))
  end

  def test_seq
    out = execute(SeqOut)
    assert_equal SeqOut::PORTS.size, out.lines.count { |l| l =~ /\S/ }
    seq_in = COMPONENTS[SeqIn]
    assert wait_until { seq_in.instance_variable_get(:@ports).values.all?(&:new?) }
    got = execute(SeqIn)
    SeqOut::PORTS.each_key do |name|
      sent = out[/^#{name} +(.*)$/, 1]
      received = got[/^#{name} +(.*)$/, 1]
      if name.start_with?("Float")
        # floats round to single precision on the way
        assert_equal sent.scan(/[\d.e+-]+/).map { |v| v.to_f.round(1) }, received.scan(/[\d.e+-]+/).map { |v| v.to_f.round(1) }
      else
        assert_equal sent, received, name
      end
    end
  end

  def test_my_service
    COMPONENTS[MyServiceProvider].activate
    assert wait_until { COMPONENTS[MyServiceProvider].state == RTC::ACTIVE_STATE }
    assert_match(/echo\(\) finished: hello/, execute(MyServiceConsumer, "echo hello\n"))
    execute(MyServiceConsumer, "set_value 1.5\n")
    assert_match(/Current remote value: 1.5/, execute(MyServiceConsumer, "get_value\n"))
    assert_match(/^hello$/, execute(MyServiceConsumer, "get_echo_history\n"))
    assert_match(/^1.5$/, execute(MyServiceConsumer, "get_value_history\n"))
  ensure
    COMPONENTS[MyServiceProvider].deactivate
  end
end
