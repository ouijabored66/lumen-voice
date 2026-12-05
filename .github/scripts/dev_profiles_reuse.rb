#!/usr/bin/env ruby
# frozen_string_literal: true
# Registers devices and bundle ids and writes one development profile per bundle id,
# reusing an EXISTING development certificate (never creates or revokes a cert).
# Output is public material only (cert DER, profile). Never prints keys or tokens.

require "openssl"
require "json"
require "net/http"
require "base64"
require "fileutils"

API = "https://api.appstoreconnect.apple.com".freeze

def die(m) = (warn m; exit 1)
def b64url(d) = Base64.urlsafe_encode64(d).delete("=")

def ecdsa_raw(der)
  seq = OpenSSL::ASN1.decode(der)
  seq.value.map { |i| b = i.value.to_s(2); b = b[-32, 32] if b.bytesize > 32; b.rjust(32, "\x00") }.join
end

def token
  kid = ENV["ASC_KEY_ID"].to_s; iss = ENV["ASC_ISSUER_ID"].to_s; p8 = ENV["ASC_KEY_P8"].to_s
  die("ASC secrets missing.") if kid.empty? || iss.empty? || p8.empty?
  key = OpenSSL::PKey.read(p8)
  now = Time.now.to_i
  h = b64url({ alg: "ES256", kid: kid, typ: "JWT" }.to_json)
  b = b64url({ iss: iss, iat: now, exp: now + 1000, aud: "appstoreconnect-v1" }.to_json)
  "#{h}.#{b}.#{b64url(ecdsa_raw(key.sign(OpenSSL::Digest::SHA256.new, "#{h}.#{b}")))}"
end

def api(method, path, body = nil, query = nil)
  uri = URI(API + path)
  uri.query = URI.encode_www_form(query) if query
  http = Net::HTTP.new(uri.host, uri.port); http.use_ssl = true
  req = { "POST" => Net::HTTP::Post, "GET" => Net::HTTP::Get }[method].new(uri)
  req["Authorization"] = "Bearer #{$tok}"
  req["Content-Type"] = "application/json"
  req.body = JSON.generate(body) if body
  res = http.request(req)
  [res.code.to_i, (JSON.parse(res.body) rescue {})]
end

def err(p) = (p.dig("errors", 0, "detail") || p.dig("errors", 0, "title") || "request failed")

udids = ENV["DEV_UDID"].to_s.split(",").map(&:strip).reject(&:empty?)
bundles = ENV["DEV_BUNDLE_ID"].to_s.split(",").map(&:strip).reject(&:empty?)
cert_id = ENV["DEV_CERT_ID"].to_s.strip
out = ARGV[0] || "dev-out"
die("udids, bundle ids, cert id required") if udids.empty? || bundles.empty? || cert_id.empty?
FileUtils.mkdir_p(out)
$tok = token

c, p = api("GET", "/v1/certificates/#{cert_id}")
die("get cert #{c}: #{err(p)}") unless c == 200
die("cert is not a development cert") unless %w[DEVELOPMENT IOS_DEVELOPMENT].include?(p.dig("data", "attributes", "certificateType"))
puts "using dev cert id=#{cert_id} name=#{p.dig('data', 'attributes', 'name')}"

dev_ids = udids.each_with_index.map do |udid, i|
  c, p = api("GET", "/v1/devices", nil, { "filter[udid]" => udid, "limit" => "10" })
  die("list devices #{c}: #{err(p)}") unless c == 200
  dev = (p["data"] || []).find { |d| d.dig("attributes", "udid").to_s.casecmp?(udid) }
  if dev
    puts "device exists id=#{dev['id']} class=#{dev.dig('attributes', 'deviceClass')} status=#{dev.dig('attributes', 'status')}"
  else
    name = i.zero? ? "Dylan iPhone" : "Dylan Device #{i + 1}"
    c, p = api("POST", "/v1/devices", { data: { type: "devices", attributes: { name: name, udid: udid, platform: "IOS" } } })
    die("register device #{c}: #{err(p)}") unless [200, 201].include?(c)
    dev = p["data"]; puts "device registered id=#{dev['id']} class=#{dev.dig('attributes', 'deviceClass')}"
  end
  dev["id"]
end

ids = ["cert=#{cert_id}"]
bundles.each_with_index do |bundle, i|
  c, p = api("GET", "/v1/bundleIds", nil, { "filter[identifier]" => bundle, "limit" => "50" })
  die("list bundle ids #{c}: #{err(p)}") unless c == 200
  bid = (p["data"] || []).find { |d| d.dig("attributes", "identifier") == bundle }
  if bid
    puts "bundle id exists #{bundle} id=#{bid['id']}"
  else
    c, p = api("POST", "/v1/bundleIds", { data: { type: "bundleIds", attributes: { identifier: bundle, name: "Sound Captions #{i.zero? ? '' : 'Watch '}#{bundle.tr('.', ' ')}".strip, platform: "IOS" } } })
    die("register bundle id #{c}: #{err(p)}") unless [200, 201].include?(c)
    bid = p["data"]; puts "bundle id registered #{bundle} id=#{bid['id']}"
  end
  name = "SC Dev #{bundle.split('.').last} #{Time.now.utc.strftime('%Y%m%d%H%M')}"
  c, p = api("POST", "/v1/profiles", { data: { type: "profiles", attributes: { name: name, profileType: "IOS_APP_DEVELOPMENT" },
    relationships: { bundleId: { data: { type: "bundleIds", id: bid["id"] } },
                     certificates: { data: [{ type: "certificates", id: cert_id }] },
                     devices: { data: dev_ids.map { |d| { type: "devices", id: d } } } } } })
  die("create profile #{bundle} #{c}: #{err(p)}") unless [200, 201].include?(c)
  prof = p["data"]
  puts "profile created #{bundle} id=#{prof['id']} name=#{name}"
  File.binwrite(File.join(out, "#{bundle}.mobileprovision"), Base64.decode64(prof.dig("attributes", "profileContent")))
  ids << "#{bundle}=#{prof['id']}"
end
File.write(File.join(out, "ids.txt"), ids.join("\n") + "\n")
