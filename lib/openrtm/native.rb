# frozen_string_literal: true

module OpenRTM
  # What the extension calls: the dispatcher threads, and the objects
  # librtmc holds as user pointers (components, providers), which stay
  # reachable from here until librtmc lets them go.
  module Native
    @lock = Mutex.new
    @kept = {}
    @factories = []

    class << self
      # A new dispatcher thread (the extension asks for one when it hands a
      # callback to the last idle one).
      def spawn_dispatcher
        Thread.new do
          Thread.current.name = "openrtm-dispatcher"
          Thread.current.report_on_exception = false
          dispatcher_loop
        end
      end

      # Makes sure n dispatchers are there to take callbacks.
      def ensure_dispatchers(n = 2)
        @lock.synchronize do
          (n - dispatcher_count).times { spawn_dispatcher }
        end
        Thread.pass until dispatcher_count >= n
      end

      def keep(obj)
        @lock.synchronize { @kept[obj.object_id] = obj }
      end

      def release(obj)
        @lock.synchronize { @kept.delete(obj.object_id) }
      end

      def kept?(obj)
        @lock.synchronize { @kept.key?(obj.object_id) }
      end

      # The index librtmc passes back to create a component of klass.
      def factory_index(klass)
        @lock.synchronize do
          i = @factories.index(klass)
          return i if i

          @factories << klass
          @factories.size - 1
        end
      end

      def factory(index)
        @lock.synchronize { @factories[index] }
      end

      # Reports an exception that a callback could not hand to anyone.
      def report(where, error)
        warn "openrtm: #{where}: #{error.class}: #{error.message}"
        warn error.backtrace.first(10).map { |l| "  #{l}" }.join("\n") if error.backtrace && $DEBUG
      end
    end
  end

  class << self
    # --- the callbacks of librtmc (on a dispatcher, with the GVL) ---

    # A component of the factory at index is being created: its Ruby object.
    def _rtmc_create(index, handle)
      klass = Native.factory(index)
      obj = klass.allocate
      obj.instance_variable_set(:@_rtc_handle, handle)
      Native.keep(obj)
      begin
        obj.__send__(:initialize, Manager.instance)
      rescue StandardError, ScriptError
        Native.release(obj)
        raise
      end
      obj
    rescue StandardError, ScriptError => e
      Native.report("creating a #{klass}", e)
      nil
    end

    # The component is gone (after on_finalize).
    def _rtmc_destroy(obj)
      obj._rtc_detach
    ensure
      Native.release(obj)
    end

    def _rtmc_module_init(manager_handle)
      Manager.instance._run_module_init(manager_handle)
    rescue StandardError, ScriptError => e
      Native.report("module init", e)
    end

    # A provided interface's servant is gone.
    def _rtmc_release(provider)
      Native.release(provider)
    end
  end
end
