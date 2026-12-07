# frozen_string_literal: true

# MyServiceConsumer: calls SimpleService::MyService through its service port
# "MyService" with commands from the console, as OpenRTM-aist's
# MyServiceConsumer example.
#
#   ruby examples/SimpleService/MyServiceConsumer.rb [-f rtc.conf] [-o key:value ...]
require "openrtm"
require_relative "MyServiceC"

class MyServiceConsumer < OpenRTM::DataFlowComponentBase
  SPEC = {
    "implementation_id" => "MyServiceConsumer", "type_name" => "MyServiceConsumer",
    "description" => "MyService Consumer Sample component", "version" => "2.0.0", "vendor" => "rustorb",
    "category" => "example", "activity_type" => "PERIODIC", "kind" => "DataFlowComponent",
    "max_instance" => "1", "language" => "Ruby", "lang_type" => "script"
  }.freeze

  USAGE = <<~TEXT
    Command list:
     echo [msg]       : echo message.
     set_value [value]: set value.
     get_value        : get current value.
     get_echo_history : get input messsage history.
     get_value_history: get input value history.
  TEXT

  def on_initialize
    port = add_corba_port("MyService")
    @myservice = port.register_consumer("myservice", "SimpleService::MyService", SimpleService::MyService)
    RTC::RTC_OK
  end

  def on_execute(_ec_id)
    print "\n#{USAGE}\n> "
    line = $stdin.gets or return RTC::RTC_OK
    command, arg = line.strip.split(" ", 2)
    case command
    when "echo" then puts "echo() finished: #{@myservice.echo(arg.to_s)}"
    when "set_value"
      @myservice.set_value(Float(arg.to_s, exception: false) || 0.0)
      puts "Set remote value: #{arg}"
    when "get_value" then puts "Current remote value: #{@myservice.get_value}"
    when "get_echo_history" then @myservice.get_echo_history.each { |m| puts m }
    when "get_value_history" then @myservice.get_value_history.each { |v| puts v }
    when nil then nil
    else puts "Invalid command or argument(s)."
    end
    RTC::RTC_OK
  rescue OpenRTM::NotConnectedError
    puts "No service connected."
    RTC::RTC_OK
  rescue CORBA::SystemException => e
    puts "The call failed: #{e.class}"
    RTC::RTC_OK
  end
end

if $PROGRAM_NAME == __FILE__
  manager = OpenRTM::Manager.init(ARGV)
  manager.module_init do |m|
    m.register_factory(MyServiceConsumer::SPEC, MyServiceConsumer)
    m.create_component("MyServiceConsumer")
  end
  manager.activate
  manager.run
end
