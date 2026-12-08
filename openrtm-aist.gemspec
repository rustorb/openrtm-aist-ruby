# frozen_string_literal: true

require_relative "lib/openrtm/version"

Gem::Specification.new do |s|
  s.name = "openrtm-aist"
  s.version = OpenRTM::VERSION
  s.summary = "OpenRTM-aist for Ruby: RT components in Ruby on OpenRTM-aist (C++) through librtmc"
  s.description = <<~TEXT
    RT components (RTCs) written in Ruby, run by OpenRTM-aist (C++) through librtmc, its
    ORB-independent C API (rustorb/openrtm-aist-c). The CORBA side of the components is the
    C++ one, on whichever ORB OpenRTM-aist was built with (omniORB, rustorb, ...); Ruby gives
    the component logic. Data and service port values are converted with rustorb's Ruby
    mapping, and the code of IDL types is generated with rustorb-idl -bruby.
  TEXT
  s.homepage = "https://github.com/rustorb/openrtm-aist-ruby"
  s.licenses = ["MIT", "Apache-2.0"]
  s.authors = ["rustorb contributors"]
  s.required_ruby_version = ">= 3.1"
  s.files = Dir["lib/**/*.rb", "ext/openrtm_ext/*.{c,rb}", "examples/**/*.{rb,idl}", "README.md",
                "LICENSE-MIT", "LICENSE-APACHE", "NOTICE"]
  s.extensions = ["ext/openrtm_ext/extconf.rb"]
  s.require_paths = ["lib"]
  # Rustorb::Cdr (values <-> CDR without an ORB) is in rustorb 0.9.0.
  s.add_dependency "rustorb", ">= 0.9.0", "< 1"
  s.metadata = {
    "source_code_uri" => "https://github.com/rustorb/openrtm-aist-ruby",
    "changelog_uri" => "https://github.com/rustorb/openrtm-aist-ruby/releases"
  }
end
