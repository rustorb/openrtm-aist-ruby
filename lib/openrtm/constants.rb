# frozen_string_literal: true

module OpenRTM
  # RTC::ReturnCode_t
  RTC_OK = 0
  RTC_ERROR = 1
  BAD_PARAMETER = 2
  UNSUPPORTED = 3
  OUT_OF_RESOURCES = 4
  PRECONDITION_NOT_MET = 5

  # RTC::LifeCycleState
  CREATED_STATE = 0
  INACTIVE_STATE = 1
  ACTIVE_STATE = 2
  ERROR_STATE = 3

  # Log levels of the component logger (RTC::Logger).
  module LogLevel
    FATAL = 1
    ERROR = 2
    WARN = 3
    INFO = 4
    DEBUG = 5
    TRACE = 6
    VERBOSE = 7
    PARANOID = 8
  end

  # A librtmc call failed. status: its rtmc_status (nil for errors of the
  # gem itself).
  class Error
    attr_reader :status
  end

  # A component's service port called a required interface that is not
  # connected to any provider.
  class NotConnectedError < Error; end

  # The integer return code of what a lifecycle method returned: an
  # Integer as is, true or nil as RTC_OK, anything else as RTC_ERROR.
  def self.return_code(value)
    case value
    when Integer then value
    when true, nil then RTC_OK
    else RTC_ERROR
    end
  end

  # The current time as an RTC::Time.
  def self.now
    ns = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
    RTC::Time.new(ns / 1_000_000_000, ns % 1_000_000_000)
  end

  # Sets data.tm to the current time (OpenRTM_aist.setTimestamp) and
  # returns data.
  def self.set_timestamp(data)
    data.tm = now
    data
  end
end

# The names OpenRTM-aist programs use (RTC::RTC_OK, RTC::ACTIVE_STATE...),
# unless RTC.idl's own generated code is loaded too.
module RTC
  %i[RTC_OK RTC_ERROR BAD_PARAMETER UNSUPPORTED OUT_OF_RESOURCES PRECONDITION_NOT_MET
     CREATED_STATE INACTIVE_STATE ACTIVE_STATE ERROR_STATE].each do |name|
    const_set(name, OpenRTM.const_get(name)) unless const_defined?(name, false)
  end
end
