# frozen_string_literal: true

# Each test file runs in its own process (rake test): a process has one
# OpenRTM manager. openrtm is required before minitest/autorun so that its
# at_exit (which stops the manager) runs after the tests.
require "openrtm"
require "minitest/autorun"

module TestHelper
  MANAGER_OPTIONS = [
    "-o", "naming.enable:NO",
    "-o", "manager.corba_servant:NO",
    "-o", "manager.shutdown_on_nortcs:NO",
    "-o", "manager.shutdown_auto:NO",
    "-o", "logger.enable:NO",
    "-o", "corba.endpoints:127.0.0.1:"
  ].freeze

  module_function

  # Waits (up to timeout seconds) until the block is true.
  def wait_until(timeout = 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      return true if yield
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end
  end

  # The next item of queue, waiting up to timeout seconds (nil then).
  def pop(queue, timeout = 5)
    wait_until(timeout) { !queue.empty? } ? queue.pop : nil
  end

  # Starts the manager once for the process: options are added to the
  # common ones, the block runs as module init.
  def start_manager(options = [], &block)
    manager = OpenRTM::Manager.init(MANAGER_OPTIONS + options)
    manager.module_init(&block)
    manager.activate
    manager.run(block: false)
    manager
  end
end
