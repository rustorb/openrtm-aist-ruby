# frozen_string_literal: true

# SeqIn: prints what comes to its InPorts (the port names and types of
# OpenRTM-aist's SeqIn example).
#
#   ruby examples/SeqIn.rb [-f rtc.conf] [-o key:value ...]
require "openrtm"

class SeqIn < OpenRTM::DataFlowComponentBase
  SPEC = {
    "implementation_id" => "SeqIn", "type_name" => "SeqIn",
    "description" => "Sequence InPort component", "version" => "2.0.0", "vendor" => "rustorb",
    "category" => "example", "activity_type" => "PERIODIC", "kind" => "DataFlowComponent",
    "max_instance" => "10", "language" => "Ruby", "lang_type" => "script"
  }.freeze

  PORTS = {
    "Octet" => RTC::TimedOctet, "Short" => RTC::TimedShort, "Long" => RTC::TimedLong,
    "Float" => RTC::TimedFloat, "Double" => RTC::TimedDouble, "OctetSeq" => RTC::TimedOctetSeq,
    "ShortSeq" => RTC::TimedShortSeq, "LongSeq" => RTC::TimedLongSeq, "FloatSeq" => RTC::TimedFloatSeq,
    "DoubleSeq" => RTC::TimedDoubleSeq
  }.freeze

  def on_initialize
    @ports = PORTS.to_h { |name, type| [name, add_in_port(name, type)] }
    RTC::RTC_OK
  end

  def on_execute(_ec_id)
    got = false
    @ports.each do |name, port|
      next unless port.new?

      puts format("%-10s %s", name, port.read.data.inspect)
      got = true
    end
    puts if got
    RTC::RTC_OK
  end
end

if $PROGRAM_NAME == __FILE__
  manager = OpenRTM::Manager.init(ARGV)
  manager.module_init do |m|
    m.register_factory(SeqIn::SPEC, SeqIn)
    m.create_component("SeqIn")
  end
  manager.activate
  manager.run
end
