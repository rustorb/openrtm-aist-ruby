# frozen_string_literal: true

module OpenRTM
  # An interface as librtmc knows it: its operations (inherited ones
  # included) in a fixed order, from rustorb's generated operation tables.
  class Interface
    MODES = { in: 1, out: 2, inout: 3 }.freeze

    attr_reader :repository_id, :operations, :handle

    @lock = Mutex.new
    @cache = {}

    class << self
      # The interface a servant class (a POA::Mod::Iface skeleton from
      # rustorb-idl -bruby, FooS.rb) implements.
      def of_servant(klass)
        cached(klass) do
          unless klass.respond_to?(:_operations) && klass.const_defined?(:IDS)
            raise ArgumentError, "#{klass} is not a skeleton class (POA::Mod::Iface from rustorb-idl -bruby)"
          end

          ids = klass::IDS
          entries = klass._operations.map { |_wire, (meth, op)| [op, meth] }
          new(ids.first, ids.drop(1), entries)
        end
      end

      # The interface of a stub module (Mod::Iface from FooC.rb).
      def of_module(mod)
        cached(mod) do
          unless mod.respond_to?(:_ops) && mod.const_defined?(:ID)
            raise ArgumentError, "#{mod} is not an interface module (Mod::Iface from rustorb-idl -bruby)"
          end

          ifaces = mod.ancestors.select { |a| a.respond_to?(:_ops) && a.const_defined?(:ID, false) }
          seen = {}
          entries = []
          ifaces.each do |a|
            a._ops.each_value do |op|
              next if seen[op.name]

              seen[op.name] = true
              entries << [op, nil]
            end
          end
          new(mod::ID, ifaces.drop(1).map { |a| a::ID }, entries)
        end
      end

      private

      def cached(key)
        @lock.synchronize { @cache[key] ||= yield }
      end
    end

    # entries: [[Rustorb::Operation, method name or nil]...]
    def initialize(repository_id, base_ids, entries)
      @repository_id = repository_id
      @operations = entries.map(&:first).freeze
      @methods = entries.map(&:last).freeze
      @index = {}
      @operations.each_with_index { |op, i| @index[op.name] = i }
      le = CdrAny::NATIVE_LITTLE_ENDIAN
      descs = @operations.map do |op|
        params = op.params.each_with_index.map do |(mode, tc), i|
          ["arg#{i}", MODES.fetch(mode), CdrAny.typecode_bytes(tc, le)]
        end
        [op.name, op.oneway ? true : false, op.result && CdrAny.typecode_bytes(op.result, le), params,
         op.exceptions.map { |e| CdrAny.typecode_bytes(e._tc, le) }]
      end
      @handle = Native.interface_create(repository_id, base_ids, descs, le)
    end

    def index_of(op_name)
      @index[op_name]
    end

    def entry(index)
      [@methods[index], @operations[index]]
    end
  end

  # A provided interface: requests come to _rtmc_dispatch on a dispatcher
  # thread and call the servant's methods, as rustorb's skeletons do (in and
  # inout arguments in order; the result and out / inout values returned,
  # several as an Array).
  class Provider
    attr_reader :servant

    def initialize(servant, interface, component)
      @servant = servant
      @interface = interface
      @component = component
    end

    def _rtmc_dispatch(index, args, little_endian, reply)
      meth, op = @interface.entry(index)
      ins = []
      op.params.each_with_index do |(mode, tc), i|
        ins << CdrAny.decode(tc, args[i], little_endian) unless mode == :out
      end
      result = begin
        unless @servant.respond_to?(meth)
          raise CORBA::NO_IMPLEMENT.new("#{@servant.class}##{meth}", 0, CORBA::COMPLETED_NO)
        end

        @servant.public_send(meth, *ins)
      rescue CORBA::UserException => e
        return user_exception(reply, op, e, little_endian)
      rescue CORBA::SystemException => e
        return system_exception(reply, e)
      rescue StandardError, ScriptError => e
        @component&._rtc_report("#{@servant.class}##{meth}", e)
        return system_exception(reply, CORBA::UNKNOWN.new(e.message, 0, CORBA::COMPLETED_MAYBE))
      end
      return 0 if op.oneway

      reply_values(reply, op, meth, result, little_endian)
    rescue CORBA::SystemException => e
      system_exception(reply, e)
    rescue StandardError, ScriptError => e
      @component&._rtc_report("#{@servant.class} request", e)
      system_exception(reply, CORBA::UNKNOWN.new(e.message, 0, CORBA::COMPLETED_MAYBE))
    end

    private

    def reply_values(reply, op, meth, result, little_endian)
      outs = op.params.each_with_index.reject { |(mode, _), _| mode == :in }
      n = (op.result ? 1 : 0) + outs.size
      values = n > 1 ? Array(result) : [result]
      if n > 1 && values.size != n
        raise CORBA::BAD_PARAM.new("#{@servant.class}##{meth} must return #{n} values", 0, CORBA::COMPLETED_YES)
      end

      i = 0
      if op.result
        Native.reply_set_result(reply, CdrAny.encode(op.result, values[0], little_endian), little_endian)
        i = 1
      end
      outs.each do |(_, tc), pos|
        Native.reply_set_out(reply, pos, CdrAny.encode(tc, values[i], little_endian), little_endian)
        i += 1
      end
      0
    rescue CORBA::SystemException => e
      system_exception(reply, e.class.new(e.message, e.minor, CORBA::COMPLETED_YES))
    end

    def user_exception(reply, op, exc, little_endian)
      klass = op.find_exception(exc._id)
      return system_exception(reply, CORBA::UNKNOWN.new("undeclared #{exc._id}", 0, CORBA::COMPLETED_MAYBE)) unless klass

      Native.reply_set_user_exception(reply, CdrAny.encode_exception(klass, exc, little_endian), little_endian)
      0
    end

    def system_exception(reply, exc)
      Native.reply_set_system_exception(reply, exc._id, exc.minor, exc.completed)
      0
    end
  end

  # A required interface: the methods of the interface module (Mod::Iface
  # from FooC.rb) call the connected provider through librtmc (DII on the
  # C++ side).
  class Consumer
    @lock = Mutex.new
    @classes = {}

    # The consumer class of an interface module.
    def self.class_for(mod)
      @lock.synchronize do
        @classes[mod] ||= Class.new(self) { include mod }
      end
    end

    attr_reader :interface

    def initialize(handle, interface)
      @handle = handle
      @interface = interface
    end

    def connected?
      Native.consumer_is_connected(@handle)
    end

    def inspect
      "#<#{self.class.superclass.name} #{@interface.repository_id}#{connected? ? '' : ' (not connected)'}>"
    end

    def _rtc_detach
      @handle.invalidate
    end

    # What the stub methods call.
    def _invoke(op, args)
      ins = op.in_params
      raise ArgumentError, "#{op.name}: #{args.size} arguments for #{ins.size}" unless args.size == ins.size

      index = @interface.index_of(op.name) or raise CORBA::BAD_OPERATION.new(op.name, 0, CORBA::COMPLETED_NO)
      le = CdrAny::NATIVE_LITTLE_ENDIAN
      k = 0
      list = op.params.map do |(mode, tc)|
        next nil if mode == :out

        v = CdrAny.encode(tc, args[k], le)
        k += 1
        v
      end
      outcome = Native.consumer_invoke(@handle, index, list, le)
      raise NotConnectedError, "#{@interface.repository_id} is not connected" if outcome.nil?

      case outcome[0]
      when :ok
        _, result, outs = outcome
        values = []
        values << CdrAny.decode(op.result, result, le) if op.result
        op.params.each_with_index do |(mode, tc), i|
          values << CdrAny.decode(tc, outs[i], le) unless mode == :in
        end
        op.oneway ? nil : op.returned(values)
      when :user_exception
        raise CdrAny.decode_exception(op, outcome[1], le)
      else
        _, id, minor, completed = outcome
        raise Rustorb::Native.system_exception(id, minor, completed)
      end
    end
  end

  # A service port (CorbaPort): provided and required interfaces.
  class CorbaPort
    attr_reader :name

    def initialize(handle, name, component)
      @handle = handle
      @name = name
      @component = component
      @consumers = []
    end

    # Provides servant (an instance of a POA::Mod::Iface subclass) as the
    # port interface instance_name of type type_name.
    def register_provider(instance_name, type_name, servant)
      iface = Interface.of_servant(servant.class)
      provider = Provider.new(servant, iface, @component)
      Native.keep(provider)
      begin
        Native.corbaport_register_provider(@handle, instance_name, type_name, iface.handle, provider)
      rescue StandardError
        Native.release(provider)
        raise
      end
      true
    end

    # Requires the interface of mod (Mod::Iface) as the port interface
    # instance_name of type type_name: the consumer, whose methods call the
    # provider it gets connected to.
    def register_consumer(instance_name, type_name, mod)
      iface = Interface.of_module(mod)
      handle = Native.corbaport_register_consumer(@handle, instance_name, type_name, iface.handle)
      consumer = Consumer.class_for(mod).new(handle, iface)
      @consumers << consumer
      consumer
    end

    def _rtc_detach
      @handle.invalidate
      @consumers.each(&:_rtc_detach)
    end
  end
end
