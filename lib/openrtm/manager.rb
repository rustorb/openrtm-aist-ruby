# frozen_string_literal: true

module OpenRTM
  # The OpenRTM-aist manager of this process (there is one).
  #
  #   manager = OpenRTM::Manager.init(ARGV)
  #   manager.module_init do |m|
  #     m.register_factory(ConsoleOut::SPEC, ConsoleOut)
  #     m.create_component("ConsoleOut")
  #   end
  #   manager.activate
  #   manager.run
  class Manager
    @lock = Mutex.new
    @instance = nil

    class << self
      # Manager::init with the command line (ARGV: -f rtc.conf, -o
      # "key:value", ...). A second call returns the same manager.
      def init(argv = ARGV)
        @lock.synchronize do
          return @instance if @instance

          Native.ensure_dispatchers
          handle = Native.manager_init([$PROGRAM_NAME, *argv].map(&:to_s))
          @instance = new(handle)
        end
      end

      def instance
        @instance
      end
    end

    def initialize(handle)
      @handle = handle
      @module_init = nil
      @running = false
    end

    # The block runs once, in activate (typically to register factories and
    # create components), with this manager.
    def module_init(&block)
      raise ArgumentError, "a block expected" unless block

      @module_init = block
      Native.manager_set_module_init(@handle)
      self
    end
    alias set_module_init_proc module_init

    def activate
      Native.manager_activate(@handle)
      self
    end

    # Runs the manager. With block (the default) it returns once the
    # manager has stopped: on terminate, on an exit of the last component
    # (manager.shutdown_on_nortcs) or on Ctrl-C. Otherwise it returns at
    # once and shutdown stops it.
    def run(block: true)
      Native.manager_run(@handle, false)
      @running = true
      join if block
      self
    end

    # Asks the manager to stop (from any thread).
    def terminate
      Native.manager_terminate
    end

    # Waits until a manager run with block: false has stopped. Every
    # component is gone (on_finalize has run) when it returns.
    def join
      return unless @running

      # The wait is on a thread of its own: Ruby then still handles signals
      # (Ctrl-C, SIGTERM) on this one, which a long call into C would hold
      # up.
      joiner = Thread.new { Native.manager_join(@handle) }
      begin
        joiner.join
      rescue SignalException => e
        # Stop the manager before the signal ends the process: Ruby would
        # otherwise wait for the manager's threads at exit, for ever.
        terminate
        joiner.join
        @running = false
        # Ctrl-C returns from run; any other signal (SIGTERM...) goes on,
        # so the process ends as by that signal.
        raise unless e.is_a?(Interrupt)
      end
      @running = false
    end

    # terminate, then join.
    def shutdown
      return unless @running

      terminate
      join
    end

    def running?
      @running
    end

    # A manager configuration value ("" when unset).
    def config(key)
      Native.manager_get_config(@handle, key.to_s)
    end

    # Registers a component type: spec is its profile (a Hash with
    # "implementation_id", "type_name", ..., and "conf.default.<name>"
    # entries), klass an RTObject subclass.
    def register_factory(spec, klass)
      raise ArgumentError, "#{klass} is not an OpenRTM::RTObject" unless klass.is_a?(Class) && klass <= RTObject

      profile = spec.flat_map { |k, v| [k.to_s, v.to_s] }
      Native.manager_register_factory(@handle, profile, Native.factory_index(klass), klass._lifecycle_mask)
      true
    end

    # Manager::createComponent("Type?instance_name=x&..."): the Ruby
    # component, or nil when it is not a Ruby one.
    def create_component(args)
      Native.manager_create_component(@handle, args.to_s)
    end

    # Finalizes and deletes a component by its instance name.
    def delete_component(instance_name)
      Native.manager_delete_component(@handle, instance_name.to_s)
    end

    # A Ruby component by its instance name, or nil.
    def get_component(instance_name)
      Native.manager_get_component(@handle, instance_name.to_s)
    end

    def _run_module_init(_handle)
      @module_init&.call(self)
    end

    def _at_exit
      shutdown
    rescue StandardError => e
      Native.report("manager shutdown at exit", e)
    end
  end

  # A manager left running (run(block: false)) stops before the VM goes.
  at_exit { Manager.instance&._at_exit }
end
