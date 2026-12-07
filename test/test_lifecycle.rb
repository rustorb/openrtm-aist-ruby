# frozen_string_literal: true

require "test_helper"

class Counter < OpenRTM::DataFlowComponentBase
  SPEC = {
    "implementation_id" => "Counter", "type_name" => "Counter", "description" => "test",
    "version" => "1.0.0", "vendor" => "test", "category" => "test", "activity_type" => "PERIODIC",
    "kind" => "DataFlowComponent", "max_instance" => "10", "language" => "Ruby", "lang_type" => "script",
    "conf.default.gain" => "3", "conf.default.label" => "a", "conf.default.flags" => "1,2",
    "conf.other.gain" => "7"
  }.freeze

  attr_reader :events, :executed, :updates

  def initialize(manager)
    super
    @events = Queue.new
    @executed = 0
    @updates = []
  end

  def on_initialize
    @events << :initialize
    bind_parameter("gain", 1)
    bind_parameter("label", "x")
    bind_parameter("flags", [0])
    bind_parameter("ratio", 0.5)
    bind_parameter("verbose", false)
    RTC::RTC_OK
  end

  def on_activated(ec_id)
    @events << [:activated, ec_id]
    RTC::RTC_OK
  end

  def on_execute(_ec_id)
    @executed += 1
    RTC::RTC_OK
  end

  def on_deactivated(_ec_id)
    @events << :deactivated
    true
  end

  def on_finalize
    @events << :finalize
    RTC::RTC_OK
  end

  def on_config_update(name, value)
    @updates << [name, value]
  end
end

# Fails in on_activated: the component goes to the error state.
class Faulty < OpenRTM::DataFlowComponentBase
  SPEC = { "implementation_id" => "Faulty", "type_name" => "Faulty", "max_instance" => "10" }.freeze

  def on_activated(_ec_id)
    raise "broken"
  end
end

# Raises in initialize: the creation fails.
class Unmakeable < OpenRTM::DataFlowComponentBase
  SPEC = { "implementation_id" => "Unmakeable", "type_name" => "Unmakeable" }.freeze

  def initialize(manager)
    super
    raise ArgumentError, "no"
  end
end

class LifecycleTest < Minitest::Test
  include TestHelper

  MANAGER = TestHelper.start_manager(["-o", "exec_cxt.periodic.rate:100"]) do |m|
    m.register_factory(Counter::SPEC, Counter)
    m.register_factory(Faulty::SPEC, Faulty)
    m.register_factory(Unmakeable::SPEC, Unmakeable)
  end

  def test_library
    assert_equal [0, 3], OpenRTM::Native.abi_version.then { |maj, min| [maj, [min, 3].min] }
    refute_empty OpenRTM::Native.orb_name
    assert_same MANAGER, OpenRTM::Manager.instance
    assert_same MANAGER, OpenRTM::Manager.init([])
    assert_equal "NO", MANAGER.config("naming.enable")
  end

  def test_lifecycle
    c = MANAGER.create_component("Counter?instance_name=counter1")
    assert_instance_of Counter, c
    assert_same MANAGER, c.manager
    assert_equal "counter1", c.instance_name
    assert_same c, MANAGER.get_component("counter1")
    assert_match(/\AIOR:/, c.ior)
    assert_equal :initialize, pop(c.events)
    assert_equal RTC::INACTIVE_STATE, c.state

    GC.compact if GC.respond_to?(:compact)
    c.activate
    assert_equal [:activated, 0], pop(c.events)
    assert wait_until { c.executed >= 5 }, "on_execute runs"
    assert_equal RTC::ACTIVE_STATE, c.state
    assert_in_delta 100.0, c.rate, 0.001
    c.set_rate(200.0)
    assert_in_delta 200.0, c.rate, 0.001

    c.deactivate
    assert_equal :deactivated, pop(c.events)
    assert wait_until { c.state == RTC::INACTIVE_STATE }

    c.exit
    assert_equal :finalize, pop(c.events)
    assert wait_until { !c.alive? }, "the component is destroyed"
    assert_nil MANAGER.get_component("counter1")
    assert_raises(OpenRTM::Error) { c.instance_name }
  end

  def test_configuration
    c = MANAGER.create_component("Counter?instance_name=counter2")
    assert_equal 3, c.config["gain"]
    assert_equal "a", c.config["label"]
    assert_equal [1, 2], c.config["flags"]
    assert_in_delta 0.5, c.config["ratio"]
    assert_equal false, c.config["verbose"]
    assert_equal "3", c.get_parameter("gain")
    assert_includes c.updates, ["gain", 3]

    c.activate_config_set("other")
    c.activate
    assert wait_until { c.config["gain"] == 7 }, "the other set's value"
    assert_includes c.updates, ["gain", 7]
    c.deactivate
    c.exit
    assert wait_until { !c.alive? }
  end

  def test_error_in_lifecycle
    c = MANAGER.create_component("Faulty?instance_name=faulty1")
    _out, err = capture_subprocess_io do
      c.activate
      assert wait_until { c.state == RTC::ERROR_STATE }, "on_activated raised: error state"
    end
    assert_match(/broken/, err) if err
    c.exit
    assert wait_until { !c.alive? }
  end

  def test_failed_creation
    _out, err = capture_io do
      assert_raises(OpenRTM::Error) { MANAGER.create_component("Unmakeable") }
    end
    assert_match(/no/, err)
  end

  def test_delete_component
    c = MANAGER.create_component("Counter?instance_name=counter3")
    assert_equal :initialize, pop(c.events)
    MANAGER.delete_component("counter3")
    assert_equal :finalize, pop(c.events)
    assert wait_until { !c.alive? }
  end

  def test_lifecycle_mask
    assert_equal 0, OpenRTM::DataFlowComponentBase._lifecycle_mask
    mask = Counter._lifecycle_mask
    %i[on_initialize on_activated on_execute on_deactivated on_finalize].each do |m|
      assert mask.anybits?(1 << OpenRTM::RTObject::LIFECYCLE.index(m)), m.to_s
    end
    refute mask.anybits?(1 << OpenRTM::RTObject::LIFECYCLE.index(:on_state_update))
  end
end
