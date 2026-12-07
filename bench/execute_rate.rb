# frozen_string_literal: true

# How fast on_execute runs in Ruby: one component on a periodic execution
# context at RATE Hz (default 1000) for SECONDS (default 5), with an InPort /
# OutPort pair written and read every period when PORTS=1 (the default).
# Prints the calls per second and the spread of the periods.
#
#   ruby -Ilib bench/execute_rate.rb
require "openrtm"

RATE = Integer(ENV.fetch("RATE", "1000"))
SECONDS = Float(ENV.fetch("SECONDS", "5"))
PORTS = ENV.fetch("PORTS", "1") == "1"

class Busy < OpenRTM::DataFlowComponentBase
  attr_reader :stamps, :received

  def on_initialize
    @stamps = []
    @received = 0
    if PORTS
      @out = add_out_port("out", RTC::TimedLong)
      @in = add_in_port("in", RTC::TimedLong)
    end
    RTC::RTC_OK
  end

  def on_execute(_ec_id)
    @stamps << Process.clock_gettime(Process::CLOCK_MONOTONIC)
    if PORTS
      @out.write(RTC::TimedLong.new(OpenRTM.now, @stamps.size))
      @received += 1 while @in.read && @in.new?
    end
    RTC::RTC_OK
  end
end

options = %w[-o naming.enable:NO -o logger.enable:NO -o manager.shutdown_on_nortcs:NO
             -o corba.endpoints:127.0.0.1:]
options += ["-o", "exec_cxt.periodic.rate:#{RATE}"]
options += ["-o", "manager.components.preconnect:busy0.out?port=busy0.in"] if PORTS
manager = OpenRTM::Manager.init(options)
comp = nil
manager.module_init do |m|
  m.register_factory({ "implementation_id" => "Busy", "type_name" => "Busy" }, Busy)
  comp = m.create_component("Busy?instance_name=busy0")
end
manager.activate
manager.run(block: false)
comp.activate
sleep SECONDS
comp.deactivate
stamps = comp.stamps.dup
manager.shutdown

periods = stamps.each_cons(2).map { |a, b| (b - a) * 1000.0 }.sort
pct = ->(q) { periods[[(periods.size * q).floor, periods.size - 1].min] }
rate = (stamps.size - 1) / (stamps.last - stamps.first)
puts format("%s, OpenRTM-aist %s on %s, target %d Hz%s",
            RUBY_DESCRIPTION.split(" (").first, OpenRTM::Native.openrtm_version, OpenRTM::Native.orb_name,
            RATE, PORTS ? ", with an OutPort -> InPort write/read per period" : "")
puts format("on_execute: %d calls in %.1f s = %.1f Hz", stamps.size, stamps.last - stamps.first, rate)
puts format("period ms: median %.3f, p99 %.3f, max %.3f", pct.(0.5), pct.(0.99), periods.last)
