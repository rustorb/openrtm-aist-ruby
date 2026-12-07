# frozen_string_literal: true

# rake compile: builds the openrtm_ext extension into lib/openrtm/ (RTMC_DIR:
#   librtmc's install prefix; OPENRTM_DIR: OpenRTM-aist's, when it is not in
#   a system place).
# rake gen: the code of the RTC data types (lib/openrtm/idl, checked in), of
#   the tests (test/gen) and of the examples, with rustorb-idl -bruby
#   (RUSTORB_IDL, default "rustorb-idl"; OPENRTM_IDL_DIR: the directory of
#   OpenRTM-aist's BasicDataType.idl, default
#   $OPENRTM_DIR/include/openrtm-2.1/rtm/idl).
# rake test (the default): compile, then each test file in its own process
#   (a process has one OpenRTM manager).

require "rbconfig"
require "fileutils"

BUILD = File.join(__dir__, "tmp", "ext")
EXT = File.join(__dir__, "lib", "openrtm", "openrtm_ext.#{RbConfig::CONFIG['DLEXT']}")
IDL = ENV.fetch("RUSTORB_IDL", "rustorb-idl")

task :compile do
  FileUtils.mkdir_p(BUILD)
  Dir.chdir(BUILD) do
    ruby File.join(__dir__, "ext", "openrtm_ext", "extconf.rb")
    sh "make"
  end
  FileUtils.cp(File.join(BUILD, "openrtm_ext.#{RbConfig::CONFIG['DLEXT']}"), EXT)
end

def openrtm_idl_dir
  ENV["OPENRTM_IDL_DIR"] || File.join(ENV.fetch("OPENRTM_DIR", "/usr/local"), "include", "openrtm-2.1", "rtm", "idl")
end

# The RTC data types the gem carries (checked in; CI checks they are up to date).
task :gen_rtc do
  dir = openrtm_idl_dir
  out = File.join(__dir__, "lib", "openrtm", "idl")
  sh "#{IDL} -bruby -C #{out} -I#{dir} " + %w[BasicDataType ExtendedDataTypes InterfaceDataTypes].map { |n|
    File.join(dir, "#{n}.idl")
  }.join(" ")
  # Only the types: these IDL files declare no interfaces.
  FileUtils.rm_f(Dir[File.join(out, "*S.rb")])
end

task :gen_test do
  gen = File.join(__dir__, "test", "gen")
  FileUtils.mkdir_p(gen)
  sh "#{IDL} -bruby -C #{gen} #{File.join(__dir__, 'test', 'idl', 'RtmcRubyTest.idl')}"
end

task :gen_examples do
  dir = File.join(__dir__, "examples", "SimpleService")
  sh "#{IDL} -bruby -C #{dir} #{File.join(dir, 'MyService.idl')}"
end

task gen: %i[gen_rtc gen_test gen_examples]

task :run_tests do
  failed = []
  FileList["test/test_*.rb"].exclude("test/test_helper.rb").sort.each do |f|
    puts "== #{f}"
    ok = system(RbConfig.ruby, "-Ilib", "-Itest", f)
    failed << f unless ok
  end
  abort "failed: #{failed.join(', ')}" unless failed.empty?
end

task test: %i[compile gen_test run_tests]
task default: :test
