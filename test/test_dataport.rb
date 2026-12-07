# frozen_string_literal: true

require "test_helper"

class Writer < OpenRTM::DataFlowComponentBase
  attr_reader :out, :seq, :str, :lonely

  def on_initialize
    @out = add_out_port("out", RTC::TimedLong)
    @seq = add_out_port("seq", RTC::TimedDoubleSeq)
    @str = add_out_port("str", RTC::TimedString)
    @lonely = add_out_port("lonely", RTC::TimedLong)
    RTC::RTC_OK
  end
end

# Passes what comes in to its OutPort, on the execution context's thread.
class Echo < OpenRTM::DataFlowComponentBase
  def on_initialize
    @in = add_in_port("in", RTC::TimedLong)
    @out = add_out_port("out", RTC::TimedLong)
    RTC::RTC_OK
  end

  def on_execute(_ec_id)
    while @in.new?
      v = @in.read
      v.data *= 10
      @out.write(v)
    end
    RTC::RTC_OK
  end
end

class Reader < OpenRTM::DataFlowComponentBase
  attr_reader :in, :seq, :str, :lonely

  def on_initialize
    @in = add_in_port("in", RTC::TimedLong)
    @seq = add_in_port("seq", RTC::TimedDoubleSeq)
    @str = add_in_port("str", RTC::TimedString)
    @lonely = add_in_port("lonely", RTC::TimedLong)
    RTC::RTC_OK
  end
end

class DataPortTest < Minitest::Test
  include TestHelper

  PRECONNECT = [
    "writer0.out?port=echo0.in",
    "echo0.out?port=reader0.in",
    "writer0.seq?port=reader0.seq&serializer.cdr.endian=big",
    "writer0.str?port=reader0.str&dataflow_type=pull"
  ].join(",")

  COMPONENTS = {}
  MANAGER = TestHelper.start_manager(["-o", "manager.components.preconnect:#{PRECONNECT}",
                                      "-o", "exec_cxt.periodic.rate:1000"]) do |m|
    m.register_factory({ "implementation_id" => "Writer", "type_name" => "Writer" }, Writer)
    m.register_factory({ "implementation_id" => "Echo", "type_name" => "Echo" }, Echo)
    m.register_factory({ "implementation_id" => "Reader", "type_name" => "Reader" }, Reader)
    COMPONENTS[:writer] = m.create_component("Writer?instance_name=writer0")
    COMPONENTS[:echo] = m.create_component("Echo?instance_name=echo0")
    COMPONENTS[:reader] = m.create_component("Reader?instance_name=reader0")
  end

  def writer = COMPONENTS[:writer]
  def reader = COMPONENTS[:reader]

  def test_connected
    assert_equal 1, writer.out.connector_count
    assert_equal 1, reader.in.connector_count
    assert_equal 0, writer.lonely.connector_count
    assert_equal 0, reader.lonely.connector_count
    assert_equal "out", writer.out.name
    assert_equal RTC::TimedLong, writer.out.data_type
  end

  def test_push_through_execution_context
    COMPONENTS[:echo].activate
    sent = (1..20).map { |i| RTC::TimedLong.new(RTC::Time.new(i, 500), i) }
    got = []
    sent.each do |v|
      assert writer.out.write(v)
      assert wait_until { reader.in.new? }, "sample #{v.data} arrives"
      got << reader.in.read while reader.in.new?
    end
    assert_equal sent.map { |v| v.data * 10 }, got.map(&:data)
    assert_equal sent.map(&:tm), got.map(&:tm)
  ensure
    COMPONENTS[:echo].deactivate
  end

  def test_big_endian_connector
    v = OpenRTM.set_timestamp(RTC::TimedDoubleSeq.new(nil, [1.5, -2.25, 1e300]))
    assert writer.seq.write(v)
    assert wait_until { reader.seq.new? }
    got = reader.seq.read
    assert_equal v.data, got.data
    assert_equal v.tm, got.tm
  end

  def test_pull
    v = RTC::TimedString.new(RTC::Time.new(0, 0), "héllo")
    assert writer.str.write(v)
    got = reader.str.read
    refute_nil got
    assert_equal "héllo", got.data
  end

  def test_unconnected
    refute writer.lonely.write(RTC::TimedLong.new(RTC::Time.new(0, 0), 1))
    assert reader.lonely.empty?
    refute reader.lonely.new?
    assert_nil reader.lonely.read
  end

  def test_bad_value
    assert_raises(CORBA::MARSHAL) { writer.out.write(RTC::TimedLong.new(RTC::Time.new(0, 0), 2**40)) }
    assert_raises(CORBA::MARSHAL) { writer.out.write("not a TimedLong") }
  end
end
