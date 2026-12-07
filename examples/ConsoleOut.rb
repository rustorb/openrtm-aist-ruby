# frozen_string_literal: true

# ConsoleOut: prints what comes to its InPort "in" (RTC::TimedLong), as
# OpenRTM-aist's ConsoleOut example.
#
#   ruby examples/ConsoleOut.rb [-f rtc.conf] [-o key:value ...]
require "openrtm"

class ConsoleOut < OpenRTM::DataFlowComponentBase
  SPEC = {
    "implementation_id" => "ConsoleOut", "type_name" => "ConsoleOut",
    "description" => "Console output component", "version" => "2.0.0", "vendor" => "rustorb",
    "category" => "example", "activity_type" => "PERIODIC", "kind" => "DataFlowComponent",
    "max_instance" => "1", "language" => "Ruby", "lang_type" => "script",
    "conf.default.prefix" => "Received: "
  }.freeze

  def on_initialize
    @in = add_in_port("in", RTC::TimedLong)
    bind_parameter("prefix", "Received: ")
    RTC::RTC_OK
  end

  def on_execute(_ec_id)
    while @in.new?
      v = @in.read
      puts "#{config['prefix']}#{v.data} (TimeStamp: #{v.tm.sec}[s] #{v.tm.nsec}[ns])"
    end
    RTC::RTC_OK
  end
end

if $PROGRAM_NAME == __FILE__
  manager = OpenRTM::Manager.init(ARGV)
  manager.module_init do |m|
    m.register_factory(ConsoleOut::SPEC, ConsoleOut)
    m.create_component("ConsoleOut")
  end
  manager.activate
  manager.run
end
