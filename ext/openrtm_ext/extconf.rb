# Builds openrtm_ext against an installed librtmc (rustorb/openrtm-aist-c).
#
# Where librtmc is: RTMC_DIR (its install prefix: include/rtmc/rtmc.h and
# lib/librtmc.so), or --with-rtmc-dir / --with-rtmc-include /
# --with-rtmc-lib, else the usual system places. The library directory goes
# into the extension's run path, so librtmc and the OpenRTM-aist it was built
# against are found without LD_LIBRARY_PATH. OPENRTM_DIR (the install
# prefix of OpenRTM-aist, when it is not in a system place) adds OpenRTM's
# library directory too. The run path is an old-style DT_RPATH, which also
# applies to librtmc's own dependencies (libRTC2, the ORB).
require "mkmf"

if (prefix = ENV["RTMC_DIR"])
  inc = File.join(prefix, "include")
  lib = %w[lib lib64].map { |d| File.join(prefix, d) }.find { |d| Dir.exist?(d) } || File.join(prefix, "lib")
  dir_config("rtmc", inc, lib)
else
  _, lib = dir_config("rtmc")
end

rpaths = []
if (ortm = ENV["OPENRTM_DIR"])
  ortm_lib = %w[lib lib64].map { |d| File.join(ortm, d) }.find { |d| Dir.exist?(d) }
  if ortm_lib
    $LDFLAGS << " -Wl,-rpath-link,#{ortm_lib}"
    rpaths << ortm_lib
  end
end

abort "rtmc/rtmc.h not found: set RTMC_DIR to librtmc's install prefix" unless have_header("rtmc/rtmc.h")
abort "librtmc not found: set RTMC_DIR to librtmc's install prefix" unless have_library("rtmc", "rtmc_abi_version")

$CFLAGS << " -std=c99 -Wall -Wextra -Wno-unused-parameter -D_POSIX_C_SOURCE=200809L"
$LIBS << " -lpthread"
rpaths = Array(lib).flat_map { |d| d.split(File::PATH_SEPARATOR) } + rpaths
if RbConfig::CONFIG["host_os"] =~ /linux/
  $DLDFLAGS << " -Wl,--disable-new-dtags"
  rpaths.uniq.each { |d| $DLDFLAGS << " -Wl,-rpath,#{d}" }
elsif RbConfig::CONFIG["host_os"] =~ /darwin/
  rpaths.uniq.each { |d| $DLDFLAGS << " -Wl,-rpath,#{d}" }
end
create_makefile("openrtm/openrtm_ext")
