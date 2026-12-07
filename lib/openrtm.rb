# frozen_string_literal: true

# OpenRTM-aist for Ruby: RT components written in Ruby on OpenRTM-aist
# (C++), through librtmc, its ORB-independent C API
# (https://github.com/rustorb/openrtm-aist-c). The CORBA side of the
# components (RTObject, ports, connectors, execution contexts) is the C++
# one; Ruby gives the component logic, and the values of data and service
# ports cross as CDR bytes that rustorb's Ruby mapping converts.
#
#   require "openrtm"
#
#   class ConsoleOut < OpenRTM::DataFlowComponentBase
#     def on_initialize
#       @in = add_in_port("in", RTC::TimedLong)
#       RTC::RTC_OK
#     end
#
#     def on_execute(ec_id)
#       puts @in.read.data if @in.new?
#       RTC::RTC_OK
#     end
#   end
#
# Licensed under MIT OR Apache-2.0.

require "corba" # rustorb: IDL types <-> CDR
require "openrtm/version"
require "openrtm/openrtm_ext"
require "openrtm/constants"
require "openrtm/native"
require "openrtm/cdr_any"
require "openrtm/config"
require "openrtm/data_port"
require "openrtm/corba_port"
require "openrtm/component"
require "openrtm/manager"
# RTC's data types (BasicDataType.idl, ExtendedDataTypes.idl,
# InterfaceDataTypes.idl), generated with rustorb-idl -bruby.
require "openrtm/idl/InterfaceDataTypesC"
