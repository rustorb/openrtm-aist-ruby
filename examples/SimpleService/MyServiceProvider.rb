# frozen_string_literal: true

# MyServiceProvider: provides SimpleService::MyService on its service port
# "MyService", as OpenRTM-aist's MyServiceProvider example.
#
#   ruby examples/SimpleService/MyServiceProvider.rb [-f rtc.conf] [-o key:value ...]
require "openrtm"
require_relative "MyServiceS"

class MyServiceImpl < POA::SimpleService::MyService
  def initialize
    super
    @echo_list = []
    @value_list = []
    @value = 0.0
  end

  def echo(msg)
    @echo_list << msg
    puts "MyService::echo() was called."
    puts "Message: #{msg}"
    msg
  end

  def get_echo_history
    puts "MyService::get_echo_history() was called."
    @echo_list.dup
  end

  def set_value(value)
    @value = value
    @value_list << value
    puts "MyService::set_value() was called."
    puts "Current value: #{value}"
  end

  def get_value
    puts "MyService::get_value() was called."
    @value
  end

  def get_value_history
    puts "MyService::get_value_history() was called."
    @value_list.dup
  end
end

class MyServiceProvider < OpenRTM::DataFlowComponentBase
  SPEC = {
    "implementation_id" => "MyServiceProvider", "type_name" => "MyServiceProvider",
    "description" => "MyService Provider Sample component", "version" => "2.0.0", "vendor" => "rustorb",
    "category" => "example", "activity_type" => "PERIODIC", "kind" => "DataFlowComponent",
    "max_instance" => "1", "language" => "Ruby", "lang_type" => "script"
  }.freeze

  def on_initialize
    @service = MyServiceImpl.new
    port = add_corba_port("MyService")
    port.register_provider("myservice", "SimpleService::MyService", @service)
    RTC::RTC_OK
  end
end

if $PROGRAM_NAME == __FILE__
  manager = OpenRTM::Manager.init(ARGV)
  manager.module_init do |m|
    m.register_factory(MyServiceProvider::SPEC, MyServiceProvider)
    m.create_component("MyServiceProvider")
  end
  manager.activate
  manager.run
end
