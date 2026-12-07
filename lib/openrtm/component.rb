# frozen_string_literal: true

module OpenRTM
  # The base of RT components written in Ruby, as RTObject_impl in C++ and
  # OpenRTM_aist.RTObject_impl in Python, with Ruby names. A subclass
  # overrides the lifecycle methods it needs; the others are never called
  # (the C++ side answers RTC_OK for them). Each returns a return code
  # (RTC::RTC_OK...; true or nil count as RTC_OK).
  #
  # Threads: the lifecycle methods run on dispatcher threads of the gem,
  # handed over from OpenRTM's execution context and ORB threads. Ruby code
  # still runs one thread at a time (the GVL).
  class RTObject
    LIFECYCLE = %i[on_initialize on_finalize on_startup on_shutdown on_activated on_deactivated
                   on_execute on_aborting on_error on_reset on_state_update on_rate_changed].freeze

    # Which lifecycle methods the class overrides (bit i: LIFECYCLE[i]).
    def self._lifecycle_mask
      LIFECYCLE.each_with_index.sum { |name, i| instance_method(name).owner == RTObject ? 0 : 1 << i }
    end

    attr_reader :manager

    # Called once the C++ component exists, with the manager (as the
    # constructor of a Python component). Ports and parameters are added in
    # on_initialize.
    def initialize(manager = nil)
      @manager = manager
    end

    def on_initialize = RTC_OK
    def on_finalize = RTC_OK
    def on_startup(_ec_id) = RTC_OK
    def on_shutdown(_ec_id) = RTC_OK
    def on_activated(_ec_id) = RTC_OK
    def on_deactivated(_ec_id) = RTC_OK
    def on_execute(_ec_id) = RTC_OK
    def on_aborting(_ec_id) = RTC_OK
    def on_error(_ec_id) = RTC_OK
    def on_reset(_ec_id) = RTC_OK
    def on_state_update(_ec_id) = RTC_OK
    def on_rate_changed(_ec_id) = RTC_OK

    # A bound configuration parameter changed (after config[name] has the
    # new value).
    def on_config_update(_name, _value); end

    # --- the component ---

    def instance_name
      Native.component_instance_name(_rtc_handle)
    end

    # The stringified object reference of the RTObject.
    def ior
      Native.component_ior(_rtc_handle)
    end

    # RTObject::exit(): on_finalize follows, and the component goes away.
    def exit
      Native.component_exit(_rtc_handle)
    end

    # false once the component is gone.
    def alive?
      !@_rtc_handle.nil? && @_rtc_handle.alive?
    end

    def activate(ec_id = 0)
      Native.component_activate(_rtc_handle, ec_id)
    end

    def deactivate(ec_id = 0)
      Native.component_deactivate(_rtc_handle, ec_id)
    end

    # RTC::CREATED_STATE, INACTIVE_STATE, ACTIVE_STATE or ERROR_STATE.
    def state(ec_id = 0)
      Native.component_state(_rtc_handle, ec_id)
    end

    def rate(ec_id = 0)
      Native.component_get_rate(_rtc_handle, ec_id)
    end

    def set_rate(hz, ec_id = 0)
      Native.component_set_rate(_rtc_handle, ec_id, hz)
    end

    # --- logging (the component's RTC::Logger) ---

    def log(level, message)
      Native.component_log(_rtc_handle, level, message.to_s)
    end

    def log_enabled?(level)
      Native.component_log_enabled(_rtc_handle, level)
    end

    { fatal: LogLevel::FATAL, error: LogLevel::ERROR, warn: LogLevel::WARN, info: LogLevel::INFO,
      debug: LogLevel::DEBUG, trace: LogLevel::TRACE, verbose: LogLevel::VERBOSE,
      paranoid: LogLevel::PARANOID }.each do |name, level|
      define_method("rtc_#{name}") { |message| log(level, message) }
    end

    # --- configuration ---

    # Binds a configuration parameter (call it in on_initialize). Its value
    # (config[name]) takes the type of default: Integer, Float, true/false,
    # Symbol, String, or an Array of one of those (comma separated).
    def bind_parameter(name, default)
      name = name.to_s
      (@_rtc_config_defaults ||= {})[name] = default
      Native.component_bind_parameter(_rtc_handle, name, Config.to_param(default))
      # OpenRTM reports the value of a parameter that a configuration set
      # holds; one only bound with its default keeps it.
      _rtmc_config_update(name, get_parameter(name)) unless config.key?(name)
      config[name]
    end

    # The values of the bound parameters, by name.
    def config
      @_rtc_config ||= {}
    end

    # The current string value of a bound parameter, as OpenRTM keeps it.
    def get_parameter(name)
      Native.component_get_parameter(_rtc_handle, name.to_s)
    end

    def activate_config_set(set_id)
      Native.component_activate_config_set(_rtc_handle, set_id.to_s)
    end

    # --- ports ---

    def add_in_port(name, type)
      handle = Native.component_add_inport(_rtc_handle, name.to_s, DataPortBase.repository_id(type))
      _rtc_add_port(InPort.new(handle, name.to_s, type))
    end

    def add_out_port(name, type)
      handle = Native.component_add_outport(_rtc_handle, name.to_s, DataPortBase.repository_id(type))
      _rtc_add_port(OutPort.new(handle, name.to_s, type))
    end

    # A service port; then register_provider / register_consumer on it.
    def add_corba_port(name)
      _rtc_add_port(CorbaPort.new(Native.component_add_corbaport(_rtc_handle, name.to_s), name.to_s, self))
    end
    alias add_port add_corba_port

    # --- what the extension calls ---

    def _rtc_handle
      h = @_rtc_handle
      raise Error, "the component is gone" if h.nil? || !h.alive?

      h
    end

    def _rtmc_lifecycle(slot, ec_id)
      name = LIFECYCLE[slot]
      OpenRTM.return_code(slot < 2 ? __send__(name) : __send__(name, ec_id))
    rescue StandardError, ScriptError => e
      _rtc_report(name, e)
      RTC_ERROR
    end

    def _rtmc_config_update(name, value)
      defaults = @_rtc_config_defaults || {}
      converted = begin
        defaults.key?(name) ? Config.convert(value, defaults[name]) : value
      rescue ArgumentError, TypeError => e
        _rtc_report("configuration #{name}=#{value.inspect}", e)
        return
      end
      config[name] = converted
      on_config_update(name, converted)
    rescue StandardError, ScriptError => e
      _rtc_report("on_config_update", e)
    end

    def _rtc_detach
      (@_rtc_ports || []).each(&:_rtc_detach)
      @_rtc_handle&.invalidate
    end

    # An exception from the component's own code: to the component's logger
    # and to stderr.
    def _rtc_report(where, error)
      message = "#{self.class}##{where}: #{error.class}: #{error.message}"
      begin
        log(LogLevel::ERROR, message) if alive?
      rescue Error
        nil
      end
      warn "openrtm: #{message}"
      warn error.backtrace.first(10).map { |l| "  #{l}" }.join("\n") if error.backtrace && $DEBUG
    end

    private

    def _rtc_add_port(port)
      (@_rtc_ports ||= []) << port
      port
    end
  end

  # The base of data flow components (DataFlowComponentBase).
  class DataFlowComponentBase < RTObject
  end
end
