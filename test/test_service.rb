# frozen_string_literal: true

require "test_helper"
require "gen/RtmcRubyTestS"

class CalcImpl < POA::RtmcRubyTest::Calc
  attr_accessor :counter

  def initialize
    super
    @notified = 0
    @counter = 0
  end

  def name = "calc"
  def add(a, b) = a + b
  def echo(s) = s
  def swap(s) = [s.reverse, s.length]
  def mirror(p) = [RtmcRubyTest::Point.new(p.y, p.x), RtmcRubyTest::Point.new(-p.x, -p.y)]
  def reverse(s) = s.reverse

  def divide(a, b)
    raise RtmcRubyTest::Failure.new("divide by zero", 7) if b.zero?

    a / b
  end

  def notify(_msg)
    @notified += 1
  end

  attr_reader :notified

  def fail_system
    raise CORBA::BAD_PARAM.new("bad", 42, CORBA::COMPLETED_NO)
  end

  def fail_ruby
    raise "a Ruby error"
  end
end

class Provider < OpenRTM::DataFlowComponentBase
  attr_reader :servant

  def on_initialize
    @servant = CalcImpl.new
    port = add_corba_port("calc")
    port.register_provider("calc", "RtmcRubyTest::Calc", @servant)
    RTC::RTC_OK
  end
end

class Consumer < OpenRTM::DataFlowComponentBase
  attr_reader :calc, :lonely, :results

  def on_initialize
    @calc = add_corba_port("calc").register_consumer("calc", "RtmcRubyTest::Calc", RtmcRubyTest::Calc)
    @lonely = add_corba_port("lonely").register_consumer("calc", "RtmcRubyTest::Calc", RtmcRubyTest::Calc)
    @results = Queue.new
    @calls = 0
    RTC::RTC_OK
  end

  # Calls the provider from the execution context's thread.
  def on_execute(_ec_id)
    if @calls < 5
      @results << @calc.add(@calls, 1)
      @calls += 1
    end
    RTC::RTC_OK
  end
end

class ServiceTest < Minitest::Test
  include TestHelper

  COMPONENTS = {}
  MANAGER = TestHelper.start_manager(["-o", "manager.components.preconnect:provider0.calc?port=consumer0.calc",
                                      "-o", "exec_cxt.periodic.rate:100"]) do |m|
    m.register_factory({ "implementation_id" => "Provider", "type_name" => "Provider" }, Provider)
    m.register_factory({ "implementation_id" => "Consumer", "type_name" => "Consumer" }, Consumer)
    COMPONENTS[:provider] = m.create_component("Provider?instance_name=provider0")
    COMPONENTS[:consumer] = m.create_component("Consumer?instance_name=consumer0")
  end
  # As in C++, a provided interface serves while its component is active.
  COMPONENTS[:provider].activate

  def calc = COMPONENTS[:consumer].calc

  def test_connected
    assert calc.connected?
    refute COMPONENTS[:consumer].lonely.connected?
    assert_kind_of RtmcRubyTest::Calc, calc
  end

  def test_calls
    assert_equal "calc", calc.name
    assert_equal 5, calc.add(2, 3)
    assert_equal(-7, calc.add(-10, 3))
    assert_equal "héllo wörld", calc.echo("héllo wörld")
    assert_equal ["cba", 3], calc.swap("abc")
    q, r = calc.mirror(RtmcRubyTest::Point.new(1.5, -2.0))
    assert_equal RtmcRubyTest::Point.new(-2.0, 1.5), q
    assert_equal RtmcRubyTest::Point.new(-1.5, 2.0), r
    assert_equal [3, 2, 1], calc.reverse([1, 2, 3])
    assert_equal [], calc.reverse([])
    assert_in_delta 2.5, calc.divide(5.0, 2.0)
  end

  # Objects librtmc holds (the servant's provider) stay where they are.
  def test_after_compaction
    GC.compact if GC.respond_to?(:compact)
    assert_equal 3, calc.add(1, 2)
    assert_equal "calc", calc.name
  end

  def test_attribute
    calc.counter = 41
    assert_equal 41, calc.counter
    assert_equal 41, COMPONENTS[:provider].servant.counter
  end

  def test_user_exception
    e = assert_raises(RtmcRubyTest::Failure) { calc.divide(1.0, 0.0) }
    assert_equal "divide by zero", e.reason
    assert_equal 7, e.code
  end

  def test_system_exception
    e = assert_raises(CORBA::BAD_PARAM) { calc.fail_system }
    assert_equal 42, e.minor
    assert_equal CORBA::COMPLETED_NO, e.completed
  end

  def test_ruby_error
    _out, err = capture_subprocess_io do
      assert_raises(CORBA::UNKNOWN) { calc.fail_ruby }
    end
    assert_match(/a Ruby error/, err) if err
  end

  def test_oneway
    before = calc.notified
    3.times { |i| calc.notify("n#{i}") }
    assert wait_until { calc.notified == before + 3 }
  end

  def test_inactive_provider
    COMPONENTS[:provider].deactivate
    assert_raises(CORBA::OBJECT_NOT_EXIST) { calc.add(1, 2) }
  ensure
    COMPONENTS[:provider].activate
  end

  def test_not_connected
    assert_raises(OpenRTM::NotConnectedError) { COMPONENTS[:consumer].lonely.add(1, 2) }
  end

  def test_bad_argument
    assert_raises(CORBA::MARSHAL) { calc.add(2**40, 1) }
    assert_raises(ArgumentError) { calc.add(1) }
  end

  def test_concurrent_calls
    threads = 8.times.map do |t|
      Thread.new { 50.times.map { |i| calc.add(t, i) } }
    end
    threads.each_with_index { |th, t| assert_equal(50.times.map { |i| t + i }, th.value) }
  end

  def test_call_from_execution_context
    c = COMPONENTS[:consumer]
    c.activate
    got = 5.times.map { pop(c.results) }
    assert_equal [1, 2, 3, 4, 5], got
  ensure
    c.deactivate
  end
end
