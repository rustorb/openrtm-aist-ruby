# frozen_string_literal: true

# SeqOut: writes random values of each basic type and sequences of them to
# its OutPorts (the port names and types of OpenRTM-aist's SeqOut example).
#
#   ruby examples/SeqOut.rb [-f rtc.conf] [-o key:value ...]
require "openrtm"

class SeqOut < OpenRTM::DataFlowComponentBase
  SPEC = {
    "implementation_id" => "SeqOut", "type_name" => "SeqOut",
    "description" => "Sequence OutPort component", "version" => "2.0.0", "vendor" => "rustorb",
    "category" => "example", "activity_type" => "PERIODIC", "kind" => "DataFlowComponent",
    "max_instance" => "10", "language" => "Ruby", "lang_type" => "script"
  }.freeze

  # Octets are letters (A-Z), as in OpenRTM-aist-Python's SeqOut: its SeqIn
  # decodes an octet sequence as UTF-8.
  PORTS = {
    "Octet" => [RTC::TimedOctet, -> { 0x41 + rand(26) }],
    "Short" => [RTC::TimedShort, -> { rand(-32_768..32_767) }],
    "Long" => [RTC::TimedLong, -> { rand(-2**31..2**31 - 1) }],
    "Float" => [RTC::TimedFloat, -> { rand * 1000 }],
    "Double" => [RTC::TimedDouble, -> { rand * 1000 }],
    "OctetSeq" => [RTC::TimedOctetSeq, -> { Array.new(10) { 0x41 + rand(26) } }],
    "ShortSeq" => [RTC::TimedShortSeq, -> { Array.new(10) { rand(-32_768..32_767) } }],
    "LongSeq" => [RTC::TimedLongSeq, -> { Array.new(10) { rand(-2**31..2**31 - 1) } }],
    "FloatSeq" => [RTC::TimedFloatSeq, -> { Array.new(10) { rand * 1000 } }],
    "DoubleSeq" => [RTC::TimedDoubleSeq, -> { Array.new(10) { rand * 1000 } }]
  }.freeze

  def on_initialize
    @ports = PORTS.to_h { |name, (type, _)| [name, add_out_port(name, type)] }
    RTC::RTC_OK
  end

  def on_execute(_ec_id)
    PORTS.each do |name, (type, make)|
      value = make.call
      @ports[name].write(OpenRTM.set_timestamp(type.new(nil, value)))
      puts format("%-10s %s", name, value.inspect)
    end
    puts
    RTC::RTC_OK
  end
end

if $PROGRAM_NAME == __FILE__
  manager = OpenRTM::Manager.init(ARGV)
  manager.module_init do |m|
    m.register_factory(SeqOut::SPEC, SeqOut)
    m.create_component("SeqOut")
  end
  manager.activate
  manager.run
end
