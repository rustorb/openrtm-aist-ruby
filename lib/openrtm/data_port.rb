# frozen_string_literal: true

module OpenRTM
  # What InPort and OutPort share.
  class DataPortBase
    attr_reader :name, :data_type

    # type: a generated IDL type (RTC::TimedLong) or a TypeCode.
    def initialize(handle, name, type)
      @handle = handle
      @name = name
      @data_type = type
    end

    def self.repository_id(type)
      Rustorb::Cdr.typecode(type).id
    end

    def _rtc_detach
      @handle.invalidate
    end
  end

  # An InPort (InPort<T>): read gives the next value from the connector, as
  # the generated Ruby type.
  class InPort < DataPortBase
    # The value read from the named connector (the first one when nil), or
    # nil when there was none to read.
    def read(connector = nil)
      bytes, little_endian = Native.inport_read(@handle, connector)
      return nil unless bytes

      Rustorb::Cdr.decode(@data_type, bytes, little_endian: little_endian)
    end

    def new?
      Native.inport_is_new(@handle)
    end
    alias is_new new?

    def empty?
      Native.inport_is_empty(@handle)
    end

    def connector_count
      Native.inport_connector_count(@handle)
    end
  end

  # An OutPort (OutPort<T>): write sends a value to every connector.
  class OutPort < DataPortBase
    # true when every connector took the value; false without connectors
    # or when one failed.
    def write(value)
      native = Rustorb::Cdr::NATIVE_LITTLE_ENDIAN
      bytes = Rustorb::Cdr.encode(@data_type, value, little_endian: native)
      other = ->(little_endian) { Rustorb::Cdr.encode(@data_type, value, little_endian: little_endian) }
      Native.outport_write(@handle, bytes, native, other)
    end

    def connector_count
      Native.outport_connector_count(@handle)
    end
  end
end
