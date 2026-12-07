# frozen_string_literal: true

# ConsoleIn: reads numbers from the console and writes them to its OutPort
# "out" (RTC::TimedLong), as OpenRTM-aist's ConsoleIn example.
#
#   ruby examples/ConsoleIn.rb [-f rtc.conf] [-o key:value ...]
require "openrtm"

class ConsoleIn < OpenRTM::DataFlowComponentBase
  SPEC = {
    "implementation_id" => "ConsoleIn", "type_name" => "ConsoleIn",
    "description" => "Console input component", "version" => "2.0.0", "vendor" => "rustorb",
    "category" => "example", "activity_type" => "PERIODIC", "kind" => "DataFlowComponent",
    "max_instance" => "1", "language" => "Ruby", "lang_type" => "script"
  }.freeze

  def on_initialize
    @out = add_out_port("out", RTC::TimedLong)
    RTC::RTC_OK
  end

  def on_execute(_ec_id)
    print "Please input number: "
    line = $stdin.gets or return RTC::RTC_OK
    value = Integer(line.strip, exception: false)
    unless value
      puts "Not a number: #{line.strip}"
      return RTC::RTC_OK
    end
    puts "Sending to subscriber: #{value}"
    @out.write(OpenRTM.set_timestamp(RTC::TimedLong.new(nil, value)))
    RTC::RTC_OK
  end
end

if $PROGRAM_NAME == __FILE__
  manager = OpenRTM::Manager.init(ARGV)
  manager.module_init do |m|
    m.register_factory(ConsoleIn::SPEC, ConsoleIn)
    m.create_component("ConsoleIn")
  end
  manager.activate
  manager.run
end
