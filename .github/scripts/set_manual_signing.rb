#!/usr/bin/env ruby
# frozen_string_literal: true
# Sets manual App Store signing on each app and extension target of the checked-out
# Xcode project, in the working tree only (never commit this). xcodebuild command-line
# settings apply to every target, so per-target values must live in the project.
#
# Usage: set_manual_signing.rb <project.xcodeproj> <profiles.json> [extra.xcconfig]
# Env:   APPLE_TEAM_ID
# profiles.json maps bundle id -> {"name", "uuid"}.

require "json"
require "xcodeproj"

def die(message)
  warn message
  exit 1
end

project_path, profiles_path, xcconfig_path = ARGV
die("Usage: set_manual_signing.rb <project> <profiles.json> [xcconfig]") if project_path.to_s.empty? || profiles_path.to_s.empty?
team = ENV["APPLE_TEAM_ID"].to_s
die("APPLE_TEAM_ID is required.") if team.empty?
profiles = JSON.parse(File.read(profiles_path))

MAIN = "com.ouijabored66.lumenvoice"
SIGNED_TYPES = /application|app-extension|watchapp|watchkit/

def parse_xcconfig(path, seen = [])
  settings = {}
  return settings if path.nil? || !File.file?(path) || seen.include?(path)

  seen << path
  File.readlines(path).each do |line|
    line = line.sub(%r{//.*}, "").strip
    if (m = line.match(/\A#include\s+"(.+)"/))
      settings.merge!(parse_xcconfig(File.expand_path(m[1], File.dirname(path)), seen))
    elsif (m = line.match(/\A([A-Za-z0-9_]+(?:\[[^\]]*\])?)\s*=\s*(.*)\z/))
      settings[m[1]] = m[2].strip
    end
  end
  settings
end

def expand(value, lookup, depth = 0)
  return value if value.nil? || depth > 6

  value.gsub(/\$\(([A-Za-z0-9_]+)\)|\$\{([A-Za-z0-9_]+)\}/) do
    name = Regexp.last_match(1) || Regexp.last_match(2)
    inner = lookup.call(name)
    inner.nil? ? "" : expand(inner.to_s, lookup, depth + 1)
  end
end

def name_guess(target)
  names = [target.name, target.product_name].compact.join(" ").downcase.gsub(/[^a-z0-9]/, "")
  return "#{MAIN}.watchkitapp.talkface" if names.include?("face")
  return "#{MAIN}.widgets" if names.include?("widget")
  return "#{MAIN}.controls" if names.include?("control")
  return "#{MAIN}.watchkitapp" if names.include?("watch")
  return MAIN if names.match?(/\Alumenvoice(app)?\z/) || target.name.casecmp?("LumenVoice")

  nil
end

# The Store.xcconfig lines are passed on the xcodebuild command line, where they would
# override per-target values, so they are only a fallback for resolving $(VARS) here.
extra = parse_xcconfig(xcconfig_path)
project = Xcodeproj::Project.open(project_path)
done = {}
project.native_targets.each do |target|
  next unless target.product_type.to_s.match?(SIGNED_TYPES)

  release = target.build_configurations.find { |c| c.name == "Release" }
  next unless release

  base = parse_xcconfig(release.base_configuration_reference&.real_path&.to_s)
  proj_cfg = project.build_configurations.find { |c| c.name == "Release" }
  lookup = lambda do |name|
    release.build_settings[name] || base[name] || extra[name] ||
      proj_cfg&.build_settings&.[](name)
  end
  resolved = expand(lookup.call("PRODUCT_BUNDLE_IDENTIFIER"), lookup).to_s.strip
  bundle = profiles.key?(resolved) ? resolved : name_guess(target)
  unless bundle && profiles.key?(bundle)
    warn "Left #{target.name} alone: bundle id is not one of the App Store bundle ids."
    next
  end
  if done.key?(bundle)
    die("Two targets (#{done[bundle]} and #{target.name}) resolve to the same bundle id #{bundle}.")
  end

  target.build_configurations.each do |config|
    s = config.build_settings
    next unless config.name == "Release"

    s.keys.grep(/\ACODE_SIGN_IDENTITY\[|\APROVISIONING_PROFILE_SPECIFIER\[|\APROVISIONING_PROFILE\[/).each { |k| s.delete(k) }
    s["CODE_SIGN_STYLE"] = "Manual"
    s["CODE_SIGN_IDENTITY"] = "Apple Distribution"
    s["DEVELOPMENT_TEAM"] = team
    s["PROVISIONING_PROFILE_SPECIFIER"] = profiles.fetch(bundle).fetch("name")
    s.delete("PROVISIONING_PROFILE")
  end
  done[bundle] = target.name
  puts "Manual signing set for target '#{target.name}' (#{bundle})"
end

missing = profiles.keys - done.keys
die("No target found for: #{missing.join(', ')}") unless missing.empty?
project.save
