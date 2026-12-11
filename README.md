# openrtm-aist-ruby

OpenRTM-aist for Ruby: RT components (RTCs) written in Ruby, run by
OpenRTM-aist (C++) through [librtmc](https://github.com/rustorb/openrtm-aist-c),
its ORB-independent C API. The gem is `openrtm-aist` (`require "openrtm"`).

The CORBA side of a component (RTObject, ports, connectors, execution
contexts, naming) is the C++ one, on whichever ORB OpenRTM-aist was built
with (omniORB, rustorb, ...). Ruby gives the component logic. Values of data
ports and service ports cross librtmc as CDR bytes, which the Ruby mapping of
[rustorb](https://github.com/rustorb/rustorb) (`Rustorb::Cdr`) converts to
and from the Ruby types that `rustorb-idl -bruby` generates. The design is
[docs/openrtm-ruby-dotnet.md](https://github.com/rustorb/rustorb/blob/main/docs/openrtm-ruby-dotnet.md)
in rustorb (Japanese).

```ruby
require "openrtm"

class ConsoleOut < OpenRTM::DataFlowComponentBase
  SPEC = { "implementation_id" => "ConsoleOut", "type_name" => "ConsoleOut",
           "category" => "example", "max_instance" => "1",
           "conf.default.prefix" => "Received: " }.freeze

  def on_initialize
    @in = add_in_port("in", RTC::TimedLong)
    bind_parameter("prefix", "Received: ")
    RTC::RTC_OK
  end

  def on_execute(_ec_id)
    puts "#{config['prefix']}#{@in.read.data}" while @in.new?
    RTC::RTC_OK
  end
end

manager = OpenRTM::Manager.init(ARGV)  # -f rtc.conf, -o key:value, ...
manager.module_init do |m|
  m.register_factory(ConsoleOut::SPEC, ConsoleOut)
  m.create_component("ConsoleOut")
end
manager.activate
manager.run                            # until Ctrl-C or the manager stops
```

## What there is

| | |
| --- | --- |
| `OpenRTM::Manager` | `init(argv)`, `module_init { \|m\| ... }`, `activate`, `run` (blocking, or `block: false` then `shutdown` / `join`), `terminate`, `register_factory(spec, klass)`, `create_component`, `delete_component`, `get_component`, `config(key)` |
| `OpenRTM::DataFlowComponentBase` | the lifecycle methods `on_initialize`, `on_finalize`, `on_startup`, `on_shutdown`, `on_activated`, `on_deactivated`, `on_execute`, `on_aborting`, `on_error`, `on_reset`, `on_state_update`, `on_rate_changed` (only the overridden ones are called); `instance_name`, `ior`, `exit`, `activate`, `deactivate`, `state`, `rate`, `set_rate`; the component logger (`rtc_info`, `rtc_error`, ...) |
| configuration | `bind_parameter(name, default)` (the value in `config[name]` takes the type of the default: Integer, Float, true/false, Symbol, String or an Array of them), `on_config_update(name, value)`, `activate_config_set` |
| data ports | `add_in_port(name, type)` → `read`, `new?`, `empty?`; `add_out_port(name, type)` → `write(value)`. Any IDL type, with the C++ connectors (push / pull, buffers, `serializer.cdr.endian`) |
| service ports | `add_corba_port(name)`, then `register_provider(instance, type, servant)` (a `POA::Mod::Iface` subclass from `FooS.rb`) and `register_consumer(instance, type, Mod::Iface)` (a consumer with the interface's methods). Operations with object references are not supported yet (librtmc) |
| RTC data types | `RTC::TimedLong` etc. from `BasicDataType.idl`, `ExtendedDataTypes.idl`, `InterfaceDataTypes.idl` (in `lib/openrtm/idl`). Other IDL: `rustorb-idl -bruby` |
| `OpenRTM.set_timestamp(data)`, `OpenRTM.now` | the `tm` of a data type |

Return codes are `RTC::RTC_OK` etc. (`true` and `nil` count as `RTC_OK`). A
Ruby exception in a lifecycle method goes to the component's logger and to
stderr, and makes the call return `RTC_ERROR`. As in C++, a provided
interface answers while its component is active.

Examples (as OpenRTM-aist's): [ConsoleIn](examples/ConsoleIn.rb),
[ConsoleOut](examples/ConsoleOut.rb), [SeqIn](examples/SeqIn.rb),
[SeqOut](examples/SeqOut.rb),
[MyServiceProvider / MyServiceConsumer](examples/SimpleService).

## Threads

OpenRTM calls the component from its own threads (each execution context, the
ORB's request threads, the manager), which are not Ruby threads and cannot
take the GVL. The extension hands each call to a pool of Ruby dispatcher
threads and waits for its result; the pool grows whenever its last idle
thread takes a call, so a slow `on_execute` never holds up another execution
context or a service call. Calls into librtmc that may wait for another
thread (activate, a service call, a write, run / join) release the GVL. Ruby
code still runs one thread at a time.

The hand-off costs little next to the execution context's own timing. On
Linux (4 cores, Ruby 3.3, OpenRTM-aist on omniORB), an execution context
asked for 1000 Hz ran `on_execute` 909 times a second in Ruby, with an
OutPort write and an InPort read in each period, which is what the same
component in C on librtmc gets on that machine (`bench/execute_rate.rb`;
asked for 20 kHz, the Ruby component made about 9000 calls a second).

## Building

Needs an installed OpenRTM-aist 2.x, librtmc (ABI 0.3 or a later 0.x) built
against it, the `rustorb` gem 0.9.0 or later (`Rustorb::Cdr`), and Ruby
3.1 or later, on Linux or macOS.

```sh
RTMC_DIR=/opt/rtmc OPENRTM_DIR=/opt/openrtm rake compile   # the extension, into lib/openrtm
pip install -r tools/rustorb-idl.txt
RTMC_DIR=/opt/rtmc OPENRTM_DIR=/opt/openrtm rake           # compile, then the tests
```

`RTMC_DIR` and `OPENRTM_DIR` are the install prefixes, when they are not in a
system place; their library directories go into the extension's run path.
`OPENRTM_DIR=/opt/openrtm gem install openrtm-aist -- --with-rtmc-dir=/opt/rtmc` does the same for an
installed gem. The extension checks librtmc's ABI version when it loads.
Prebuilt librtmc for the OpenRTM-aist 2.1.0 packages of openrtm.org is on the
[librtmc releases](https://github.com/rustorb/openrtm-aist-c/releases).

CI (`.github/workflows/ci.yml`) builds OpenRTM-aist on omniORB and librtmc at
pinned commits, installs the released `rustorb` gem, and runs the tests on
Ruby 3.1 and 3.3.

## License

MIT OR Apache-2.0 ([LICENSE-MIT](LICENSE-MIT), [LICENSE-APACHE](LICENSE-APACHE)).
The code in `lib/openrtm/idl` is generated from OpenRTM-aist's IDL files
(AIST); see [NOTICE](NOTICE).
