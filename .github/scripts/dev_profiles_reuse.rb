#!/usr/bin/env ruby
# frozen_string_literal: true
# Registers devices and bundle ids and writes one development profile per bundle id for the
# STORED development cert (DEV_CERT_P12_*). Never creates or revokes a cert. With DEV_IPA_URL it
# also signs that IPA, giving each nested app (e.g. Watch/*.app) its own profile and entitlements.
# Output is public material plus the signed IPA. Never prints keys, passwords or tokens.
# Output is public material only (cert DER, profile). Never prints keys or tokens.

require "openssl"
require "json"
require "net/http"
require "base64"
require "fileutils"
require "shellwords"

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

def shred(*paths)
  paths.flatten.compact.each do |p|
    next unless File.file?(p)
    File.binwrite(p, "\0" * File.size(p)) rescue nil
    File.delete(p) rescue nil
  end
end

def plist_value(path, key)
  out = IO.popen(["python3", "-c", "import plistlib,sys;print(plistlib.load(open(sys.argv[1],'rb')).get(sys.argv[2],''))", path, key], &:read)
  out.to_s.strip
end

def profile_entitlements(prov, ent)
  plist = "#{prov}.plist"
  die("Could not decode a profile.") unless system("openssl", "smime", "-inform", "der", "-verify", "-noverify", "-in", prov, "-out", plist, err: File::NULL)
  ok = system("python3", "-c", "import plistlib,sys;plistlib.dump(plistlib.load(open(sys.argv[1],'rb'))['Entitlements'],open(sys.argv[2],'wb'))", plist, ent)
  File.delete(plist) rescue nil
  die("Could not read profile entitlements.") unless ok
end

def rcodesign_bin(dir)
  found = %w[/usr/local/bin/rcodesign /tmp/rcodesign].find { |p| File.executable?(p) }
  return found if found
  tgz = File.join(dir, "rcodesign.tgz")
  url = "https://github.com/indygreg/apple-platform-rs/releases/download/apple-codesign/0.29.0/apple-codesign-0.29.0-x86_64-unknown-linux-musl.tar.gz"
  die("Could not download rcodesign.") unless system("curl", "-sSL", "-o", tgz, url) && system("tar", "-xzf", tgz, "-C", dir)
  exe = Dir[File.join(dir, "apple-codesign-*/rcodesign")].first or die("rcodesign missing.")
  File.chmod(0o755, exe)
  exe
end

udids = ENV["DEV_UDID"].to_s.split(",").map(&:strip).reject(&:empty?)
bundles = ENV["DEV_BUNDLE_ID"].to_s.split(",").map(&:strip).reject(&:empty?)
p12_b64 = ENV["DEV_CERT_P12_BASE64"].to_s
p12_pw = ENV["DEV_CERT_P12_PASSWORD"].to_s
ipa_url = ENV["DEV_IPA_URL"].to_s.strip
out = ARGV[0] || "dev-out"
die("udids and bundle ids required") if udids.empty? || bundles.empty?
die("DEV_CERT_P12_BASE64 / DEV_CERT_P12_PASSWORD are not set. This command never creates a cert.") if p12_b64.empty? || p12_pw.empty?
FileUtils.mkdir_p(out)
work = File.join(File.dirname(File.expand_path(out)), "reuse-work")
FileUtils.mkdir_p(work); File.chmod(0o700, work)
sensitive = []
$tok = token

begin
  p12 = begin
    OpenSSL::PKCS12.new(Base64.decode64(p12_b64), p12_pw)
  rescue OpenSSL::PKCS12::PKCS12Error
    die("Could not open the stored dev p12.")
  end
  die("The stored p12 has no certificate or key.") if p12.certificate.nil? || p12.key.nil?
  x509 = p12.certificate
  die("The stored dev cert has expired.") if x509.not_after < Time.now

  cert = nil
  c, p = api("GET", "/v1/certificates", nil, { "limit" => "200" })
  die("list certs #{c}: #{err(p)}") unless c == 200
  cert = (p["data"] || []).find { |d| Base64.decode64(d.dig("attributes", "certificateContent").to_s) == x509.to_der }
  die("The stored dev cert is not in App Store Connect (revoked?).") unless cert
  die("The stored cert is not a development cert.") unless cert.dig("attributes", "certificateType").to_s.include?("DEVELOPMENT")
  cert_id = cert["id"]
  puts "using stored dev cert id=#{cert_id} name=#{cert.dig('attributes', 'name')}"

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
      dev = p["data"]; puts "device registered id=#{dev['id']}"
    end
    dev["id"]
  end

  ids = ["cert=#{cert_id}"]
  profiles = {}
  bundles.each do |bundle|
    c, p = api("GET", "/v1/bundleIds", nil, { "filter[identifier]" => bundle, "limit" => "50" })
    die("list bundle ids #{c}: #{err(p)}") unless c == 200
    bid = (p["data"] || []).find { |d| d.dig("attributes", "identifier") == bundle }
    unless bid
      c, p = api("POST", "/v1/bundleIds", { data: { type: "bundleIds", attributes: { identifier: bundle, name: bundle.tr(".", " "), platform: "IOS" } } })
      die("register bundle id #{c}: #{err(p)}") unless [200, 201].include?(c)
      bid = p["data"]
    end
    name = "SC Dev #{bundle.split('.').last} #{Time.now.utc.strftime('%Y%m%d%H%M%S')}"
    c, p = api("POST", "/v1/profiles", { data: { type: "profiles", attributes: { name: name, profileType: "IOS_APP_DEVELOPMENT" },
      relationships: { bundleId: { data: { type: "bundleIds", id: bid["id"] } },
                       certificates: { data: [{ type: "certificates", id: cert_id }] },
                       devices: { data: dev_ids.map { |d| { type: "devices", id: d } } } } } })
    die("create profile #{bundle} #{c}: #{err(p)}") unless [200, 201].include?(c)
    path = File.join(out, "#{bundle}.mobileprovision")
    File.binwrite(path, Base64.decode64(p.dig("data", "attributes", "profileContent")))
    profiles[bundle] = path
    puts "profile created #{bundle} id=#{p.dig('data', 'id')}"
    ids << "#{bundle}=#{p.dig('data', 'id')}"
  end
  File.write(File.join(out, "ids.txt"), ids.join("\n") + "\n")

  unless ipa_url.empty?
    dl = File.join(work, "dl"); FileUtils.mkdir_p(dl)
    zip = File.join(dl, "in.zip")
    die("Could not download the unsigned IPA.") unless system("curl", "-sSL", "--fail", "-o", zip, ipa_url)
    system("unzip", "-qo", zip, "-d", dl, err: File::NULL)
    ipa = Dir[File.join(dl, "**", "*.ipa")].first || zip
    stage = File.join(work, "stage"); FileUtils.rm_rf(stage); FileUtils.mkdir_p(stage)
    die("Could not unzip the IPA.") unless system("unzip", "-qo", ipa, "-d", stage)
    app = Dir[File.join(stage, "Payload", "*.app")].first or die("No app in the IPA.")
    # Sign nested apps first, each as its own main bundle (scoped -e only reaches one slice
    # of a fat binary), then the outer app without re-signing what is nested.
    targets = Dir[File.join(app, "{Watch,PlugIns}", "*.{app,appex}")] + [app]
    key_pem = File.join(work, "k.pem"); cert_pem = File.join(work, "c.pem")
    old = File.umask(0o077)
    File.write(key_pem, p12.key.to_pem); File.write(cert_pem, x509.to_pem)
    File.umask(old)
    sensitive.push(key_pem, cert_pem)
    rc = rcodesign_bin(work)
    targets.each do |dir|
      bid = plist_value(File.join(dir, "Info.plist"), "CFBundleIdentifier")
      prov = profiles[bid] or die("No profile requested for bundle #{bid}.")
      FileUtils.cp(prov, File.join(dir, "embedded.mobileprovision"))
      ent = File.join(work, "#{bid}.ent.plist")
      profile_entitlements(prov, ent)
      extra = dir == app ? ["--exclude", "**"] : []
      puts "signing #{dir == app ? 'main app' : dir.delete_prefix(app + '/')} as #{bid}"
      ok = system(rc, "sign", "--timestamp-url", "none", "--pem-file", key_pem, "--pem-file", cert_pem, "-e", ent, *extra, dir, out: File::NULL, err: File::NULL)
      unless ok
        shred(key_pem, cert_pem)
        die("Could not sign #{bid}.")
      end
    end
    shred(key_pem, cert_pem)
    dest = File.join(out, "SoundCaptions-dev.ipa")
    die("Could not zip the signed IPA.") unless system("bash", "-c", "cd #{Shellwords.escape(stage)} && zip -qr #{Shellwords.escape(dest)} Payload")
    puts "signed IPA written (#{File.size(dest)} bytes), version #{plist_value(File.join(app, 'Info.plist'), 'CFBundleVersion')}"
  end
ensure
  shred(*sensitive)
end
