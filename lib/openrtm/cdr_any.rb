# frozen_string_literal: true

module OpenRTM
  # The values of service port calls as librtmc carries them: the CDR of an
  # any (its TypeCode, then the value) from offset 0, and TypeCodes as CDR.
  # A user exception's value in an any starts with its repository id.
  module CdrAny
    NATIVE_LITTLE_ENDIAN = Rustorb::Cdr::NATIVE_LITTLE_ENDIAN

    module_function

    def typecode_bytes(tc, little_endian = NATIVE_LITTLE_ENDIAN)
      Rustorb::Cdr.write(little_endian: little_endian) do |out|
        Rustorb::Marshal.write(out, CORBA._tc_TypeCode, tc)
      end
    end

    def encode(tc, value, little_endian = NATIVE_LITTLE_ENDIAN)
      Rustorb::Cdr.write(little_endian: little_endian) do |out|
        Rustorb::Marshal.write(out, CORBA._tc_TypeCode, tc)
        Rustorb::Marshal.write(out, tc, value)
      end
    end

    # The value of an any whose type is tc (the declared type: the TypeCode
    # in the bytes is skipped).
    def decode(tc, bytes, little_endian = NATIVE_LITTLE_ENDIAN)
      Rustorb::Cdr.read(bytes, little_endian: little_endian) do |inp|
        Rustorb::Marshal.read(inp, CORBA._tc_TypeCode)
        Rustorb::Marshal.read(inp, tc)
      end
    end

    def encode_exception(klass, exc, little_endian = NATIVE_LITTLE_ENDIAN)
      Rustorb::Cdr.write(little_endian: little_endian) do |out|
        Rustorb::Marshal.write(out, CORBA._tc_TypeCode, klass._tc)
        Rustorb::Marshal.write(out, CORBA._tc_string, klass::ID)
        Rustorb::Marshal.write(out, klass._tc, exc)
      end
    end

    # The user exception (one of op's) that the any holds, or
    # CORBA::UNKNOWN for one op does not declare.
    def decode_exception(op, bytes, little_endian = NATIVE_LITTLE_ENDIAN)
      Rustorb::Cdr.read(bytes, little_endian: little_endian) do |inp|
        Rustorb::Marshal.read(inp, CORBA._tc_TypeCode)
        id = Rustorb::Marshal.read(inp, CORBA._tc_string)
        klass = op.find_exception(id)
        next CORBA::UNKNOWN.new("undeclared user exception #{id}", 0, CORBA::COMPLETED_YES) unless klass

        Rustorb::Marshal.read(inp, klass._tc)
      end
    end
  end
end
