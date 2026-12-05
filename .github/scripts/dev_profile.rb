#!/usr/bin/env ruby
# frozen_string_literal: true
# Development cert + profile helper. Never prints keys, tokens, p12, or passwords.
#
# Reuses DEV_CERT_P12_BASE64 / DEV_CERT_P12_PASSWORD when both are set.
# Otherwise creates exactly ONE development certificate, stores those secrets
# (needs GH_SECRETS_TOKEN and GITHUB_REPOSITORY), then continues.
# Registers devices and bundle IDs (comma-separated DEV_UDID / DEV_BUNDLE_ID),
# writes IOS_APP_DEVELOPMENT profiles, and optionally signs an unsigned IPA
# from another repo's Actions artifact (DEV_IPA_REPO, DEV_IPA_RUN_ID,
# DEV_IPA_ARTIFACT). Output is public material only (cert DER, profiles, IPA).

require "openssl"
require "json"
require "net/http"
require "base64"
require "fileutils"
require "securerandom"
require "time"
require "open3"

API = "https://api.appstoreconnect.apple.com".freeze

def die(m)
  warn m
  exit 1
end

def b64url(d) = Base64.urlsafe_encode64(d).delete("=")

def ecdsa_raw(der)
  seq = OpenSSL::ASN1.decode(der)
  seq.value.map { |i| b = i.value.to_s(2); b = b[-32, 32] if b.bytesize > 32; b.rjust(32, "\x00") }.join
end

def token
  kid = ENV["ASC_KEY_ID"].to_s
  iss = ENV["ASC_ISSUER_ID"].to_s
  p8 = ENV["ASC_KEY_P8"].to_s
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
  http = Net::HTTP.new(uri.host, uri.port)
  http.use_ssl = true
  klass = { "POST" => Net::HTTP::Post, "GET" => Net::HTTP::Get, "DELETE" => Net::HTTP::Delete }.fetch(method)
  req = klass.new(uri)
  req["Authorization"] = "Bearer #{$tok}"
  req["Content-Type"] = "application/json"
  req.body = JSON.generate(body) if body
  res = http.request(req)
  [res.code.to_i, (res.body.to_s.empty? ? {} : (JSON.parse(res.body) rescue {}))]
end

def err(p) = (p.dig("errors", 0, "detail") || p.dig("errors", 0, "title") || "request failed")

def shred(*paths)
  paths.each do |path|
    next unless path && File.exist?(path)
    system("shred", "-u", path, err: File::NULL) || begin
      File.binwrite(path, "\x00" * File.size(path))
      File.delete(path)
    end
  rescue StandardError
    nil
  end
end

def store_secret(name, value, repo, gh_token)
  _out, status = Open3.capture2e({ "GH_TOKEN" => gh_token }, "gh", "secret", "set", name, "--repo", repo, stdin_data: value)
  status.success?
end

def split_list(raw)
  raw.to_s.split(/[,\s]+/).map(&:strip).reject(&:empty?)
end

def team_from_der(der)
  cert = OpenSSL::X509::Certificate.new(der)
  cert.subject.to_a.each { |kind, value, _| return value if kind == "OU" && !value.to_s.empty? }
  nil
end

def match_asc_cert(x509)
  der_b64 = Base64.strict_encode64(x509.to_der)
  serial = x509.serial.to_s(16).upcase.sub(/\A0+/, "")
  c, p = api("GET", "/v1/certificates", nil, { "limit" => "200" })
  die("list certificates #{c}: #{err(p)}") unless c == 200
  (p["data"] || []).find do |item|
    attrs = item["attributes"] || {}
    next false unless attrs["certificateType"].to_s.include?("DEVELOPMENT")
    attrs["certificateContent"].to_s.delete("\n") == der_b64 ||
      attrs["serialNumber"].to_s.upcase.sub(/\A0+/, "") == serial
  end
end

def ensure_device(udid)
  c, p = api("GET", "/v1/devices", nil, { "filter[udid]" => udid, "limit" => "10" })
  die("list devices #{c}: #{err(p)}") unless c == 200
  dev = (p["data"] || []).find { |d| d.dig("attributes", "udid").to_s.casecmp?(udid) }
  if dev
    puts "device exists id=#{dev['id']} status=#{dev.dig('attributes', 'status')}"
    return dev
  end
  c, p = api("POST", "/v1/devices", { data: { type: "devices", attributes: { name: "Dylan iPhone", udid: udid, platform: "IOS" } } })
  die("register device #{c}: #{err(p)}") unless [200, 201].include?(c)
  puts "device registered id=#{p.dig('data', 'id')}"
  p["data"]
end

def ensure_bundle(identifier)
  c, p = api("GET", "/v1/bundleIds", nil, { "filter[identifier]" => identifier, "limit" => "50" })
  die("list bundle ids #{c}: #{err(p)}") unless c == 200
  bid = (p["data"] || []).find { |d| d.dig("attributes", "identifier") == identifier }
  if bid
    puts "bundle id exists id=#{bid['id']} identifier=#{identifier}"
    return bid
  end
  name = identifier.include?("soundcaptions") ? "Sound Captions" : identifier
  platform = identifier.include?("watch") ? "WATCH_OS" : "IOS"
  c, p = api("POST", "/v1/bundleIds", { data: { type: "bundleIds", attributes: { identifier: identifier, name: name, platform: platform } } })
  if c >= 400 && platform == "WATCH_OS"
    c, p = api("POST", "/v1/bundleIds", { data: { type: "bundleIds", attributes: { identifier: identifier, name: name, platform: "IOS" } } })
  end
  die("register bundle id #{identifier} #{c}: #{err(p)}") unless [200, 201].include?(c)
  puts "bundle id registered id=#{p.dig('data', 'id')} identifier=#{identifier}"
  p["data"]
end

def ensure_profile(bundle_id, identifier, cert_id, device_ids)
  name = "Dev #{identifier} #{Time.now.utc.strftime('%Y%m%d%H%M%S')}"
  c, p = api("POST", "/v1/profiles", { data: {
    type: "profiles",
    attributes: { name: name, profileType: "IOS_APP_DEVELOPMENT" },
    relationships: {
      bundleId: { data: { type: "bundleIds", id: bundle_id } },
      certificates: { data: [{ type: "certificates", id: cert_id }] },
      devices: { data: device_ids.map { |id| { type: "devices", id: id } } },
    },
  } })
  die("create profile #{identifier} #{c}: #{err(p)}") unless [200, 201].include?(c)
  puts "profile created id=#{p.dig('data', 'id')} name=#{name}"
  p["data"]
end

def build_p12(key_path, cer_path, work, password)
  pem_path = File.join(work, "dev.pem")
  p12_path = File.join(work, "dev.p12")
  die("Could not read the new certificate.") unless system("openssl", "x509", "-inform", "DER", "-in", cer_path, "-out", pem_path)
  ok = system(
    { "P12_PW" => password },
    "openssl", "pkcs12", "-export",
    "-inkey", key_path, "-in", pem_path, "-out", p12_path,
    "-legacy",
    "-keypbe", "PBE-SHA1-3DES", "-certpbe", "PBE-SHA1-3DES", "-macalg", "sha1",
    "-passout", "env:P12_PW"
  )
  unless ok
    ok = system(
      { "P12_PW" => password },
      "openssl", "pkcs12", "-export",
      "-inkey", key_path, "-in", pem_path, "-out", p12_path,
      "-passout", "env:P12_PW"
    )
  end
  die("Could not pack the development identity.") unless ok
  p12_path
end

def write_key_pem(key, path)
  File.write(path, key.to_pem)
  File.chmod(0o600, path)
end

def write_cert_pem(x509, path)
  File.write(path, x509.to_pem)
  File.chmod(0o600, path)
end

def extract_entitlements(provision_path, ent_path)
  plist_path = "#{provision_path}.plist"
  ok = system("openssl", "smime", "-inform", "der", "-verify", "-noverify", "-in", provision_path, "-out", plist_path, err: File::NULL)
  die("Could not decode the provisioning profile.") unless ok
  py = <<~PY
    import plistlib, sys
    d = plistlib.load(open(sys.argv[1], "rb"))
    plistlib.dump(d["Entitlements"], open(sys.argv[2], "wb"))
  PY
  ok = system("python3", "-c", py, plist_path, ent_path)
  shred(plist_path)
  die("Could not extract entitlements.") unless ok
end

def install_rcodesign(bin_dir)
  existing = %w[/usr/local/bin/rcodesign /tmp/rcodesign].find { |p| File.executable?(p) }
  return existing if existing
  tarball = File.join(bin_dir, "rcodesign.tgz")
  url = "https://github.com/indygreg/apple-platform-rs/releases/download/apple-codesign/0.29.0/apple-codesign-0.29.0-x86_64-unknown-linux-musl.tar.gz"
  die("Could not download rcodesign.") unless system("curl", "-sSL", "-o", tarball, url)
  die("Could not unpack rcodesign.") unless system("tar", "-xzf", tarball, "-C", bin_dir)
  exe = Dir[File.join(bin_dir, "apple-codesign-*/rcodesign")].first
  die("rcodesign missing from the archive.") if exe.nil?
  File.chmod(0o755, exe)
  exe
end

def sign_ipa(ipa_path, key_path, cert_pem_path, provision_path, ent_path, dest_ipa, work)
  app_dir = File.join(work, "sign")
  FileUtils.rm_rf(app_dir)
  FileUtils.mkdir_p(app_dir)
  die("Could not unzip the IPA.") unless system("unzip", "-qo", ipa_path, "-d", app_dir)
  apps = Dir[File.join(app_dir, "Payload", "*.app")]
  die("The IPA has no Payload app.") if apps.empty?
  die("The IPA has more than one app; this signer expects one.") if apps.size > 1
  app = apps.first
  FileUtils.cp(provision_path, File.join(app, "embedded.mobileprovision"))
  rcodesign = install_rcodesign(work)
  ok = system(
    rcodesign, "sign",
    "--timestamp-url", "none",
    "--pem-file", key_path,
    "--pem-file", cert_pem_path,
    "--entitlements-xml-file", ent_path,
    app
  )
  die("Could not sign the app.") unless ok
  FileUtils.rm_f(dest_ipa)
  ok = system("bash", "-lc", "cd #{app_dir.shellescape} && zip -qr #{dest_ipa.shellescape} Payload")
  die("Could not zip the signed IPA.") unless ok
end

class String
  def shellescape
    require "shellwords"
    Shellwords.escape(self)
  end
end

# ---------------------------------------------------------------------------

udids = split_list(ENV["DEV_UDID"])
bundles = split_list(ENV["DEV_BUNDLE_ID"])
out = ARGV[0] || "dev-out"
die("DEV_UDID and DEV_BUNDLE_ID are required.") if udids.empty? || bundles.empty?
FileUtils.mkdir_p(out)
work = File.join(File.dirname(File.expand_path(out)), "dev-key-work")
FileUtils.mkdir_p(work)
File.chmod(0o700, work)
$tok = token

p12_b64 = ENV["DEV_CERT_P12_BASE64"].to_s
p12_pw = ENV["DEV_CERT_P12_PASSWORD"].to_s
key = nil
x509 = nil
cert_id = nil
reused = false
created_id = nil
sensitive = []

begin
  if !p12_b64.empty? && !p12_pw.empty?
    p12_path = File.join(work, "stored.p12")
    File.binwrite(p12_path, Base64.decode64(p12_b64))
    File.chmod(0o600, p12_path)
    sensitive << p12_path
    begin
      p12 = OpenSSL::PKCS12.new(File.binread(p12_path), p12_pw)
    rescue OpenSSL::PKCS12::PKCS12Error
      die("Could not open DEV_CERT_P12_BASE64 with DEV_CERT_P12_PASSWORD.")
    end
    die("The stored p12 has no certificate or private key.") if p12.certificate.nil? || p12.key.nil?
    x509 = p12.certificate
    key = p12.key
    die("The stored development certificate has expired.") if x509.not_after < Time.now
    asc = match_asc_cert(x509)
    die("The stored development certificate is not in App Store Connect (revoked or missing). Clear DEV_CERT_P12_* only if you mean to create a new one.") unless asc
    kind = asc.dig("attributes", "certificateType").to_s
    die("Stored cert id=#{asc['id']} is type #{kind}, not DEVELOPMENT.") unless kind.include?("DEVELOPMENT")
    cert_id = asc["id"]
    reused = true
    puts "reusing stored dev cert id=#{cert_id} name=#{asc.dig('attributes', 'name')} expires=#{asc.dig('attributes', 'expirationDate')}"
  else
    gh_token = ENV["GH_SECRETS_TOKEN"].to_s
    repo = ENV["GITHUB_REPOSITORY"].to_s
    die("DEV_CERT_P12_BASE64 and DEV_CERT_P12_PASSWORD are not set, and GH_SECRETS_TOKEN plus GITHUB_REPOSITORY are required to create and store a new cert.") if gh_token.empty? || repo.empty?
    die("The gh CLI is required.") unless system("gh", "--version", out: File::NULL, err: File::NULL)
    _out, st = Open3.capture2e({ "GH_TOKEN" => gh_token }, "gh", "secret", "list", "--repo", repo)
    die("GH_SECRETS_TOKEN cannot read this repo's Actions secrets. Nothing was created.") unless st.success?

    key_path = File.join(work, "dev.key")
    csr_path = File.join(work, "dev.csr")
    cer_path = File.join(work, "dev.cer")
    pem_path = File.join(work, "dev.pem")
    p12_path = File.join(work, "dev.p12")
    sensitive.push(key_path, csr_path, cer_path, pem_path, p12_path)

    old_umask = File.umask(0o077)
    ok = system(
      "openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes",
      "-keyout", key_path, "-out", csr_path, "-subj", "/CN=SoundCaptions USB Dev/C=US"
    )
    File.umask(old_umask)
    die("Could not make a certificate request.") unless ok

    c, p = api("POST", "/v1/certificates", { data: { type: "certificates", attributes: { certificateType: "DEVELOPMENT", csrContent: File.read(csr_path) } } })
    die("create dev cert #{c}: #{err(p)}") unless [200, 201].include?(c)
    created_id = p.dig("data", "id")
    cert_id = created_id
    der = Base64.decode64(p.dig("data", "attributes", "certificateContent").to_s)
    die("The new certificate was empty.") if der.empty?
    File.binwrite(cer_path, der)
    x509 = OpenSSL::X509::Certificate.new(der)
    key = OpenSSL::PKey.read(File.read(key_path))
    password = SecureRandom.hex(32)
    packed = build_p12(key_path, cer_path, work, password)
    p12_b64_new = Base64.strict_encode64(File.binread(packed))
    ok_pw = store_secret("DEV_CERT_P12_PASSWORD", password, repo, gh_token)
    ok_p12 = ok_pw ? store_secret("DEV_CERT_P12_BASE64", p12_b64_new, repo, gh_token) : false
    unless ok_pw && ok_p12
      warn "!!! Could not store the dev cert secrets. A development certificate WAS created (id=#{cert_id}) and its key may be lost if this run does not finish."
      die("Could not store DEV_CERT_P12_BASE64 and DEV_CERT_P12_PASSWORD.")
    end
    puts "dev cert created id=#{cert_id} name=#{p.dig('data', 'attributes', 'name')} expires=#{p.dig('data', 'attributes', 'expirationDate')}"
    puts "stored repo secrets DEV_CERT_P12_BASE64 and DEV_CERT_P12_PASSWORD"
  end

  File.binwrite(File.join(out, "dev.cer"), x509.to_der)

  devices = udids.map { |u| ensure_device(u) }
  device_ids = devices.map { |d| d["id"] }
  bids = bundles.map { |b| ensure_bundle(b) }
  lines = ["cert=#{cert_id}", "reused=#{reused}"]
  devices.each { |d| lines << "device=#{d['id']}" }
  primary_profile = nil
  bids.each do |bid|
    identifier = bid.dig("attributes", "identifier")
    prof = ensure_profile(bid["id"], identifier, cert_id, device_ids)
    content = Base64.decode64(prof.dig("attributes", "profileContent").to_s)
    fname = bids.size == 1 ? "dev.mobileprovision" : "#{identifier}.mobileprovision"
    File.binwrite(File.join(out, fname), content)
    lines << "profile=#{prof['id']} bundle=#{identifier} file=#{fname}"
    primary_profile = File.join(out, fname) if identifier == bundles.first || primary_profile.nil?
  end
  File.write(File.join(out, "ids.txt"), lines.join("\n") + "\n")

  ipa_run = ENV["DEV_IPA_RUN_ID"].to_s.strip
  ipa_url = ENV["DEV_IPA_URL"].to_s.strip
  unless ipa_run.empty? && ipa_url.empty?
    die("The stored or new identity is missing a key, cannot sign.") if key.nil? || x509.nil?
    ipa_dir = File.join(work, "ipa")
    FileUtils.mkdir_p(ipa_dir)
    if !ipa_url.empty?
      zip_path = File.join(ipa_dir, "ipa.zip")
      die("Could not download the unsigned IPA.") unless system("curl", "-sSL", "-o", zip_path, ipa_url)
      system("unzip", "-qo", zip_path, "-d", ipa_dir, err: File::NULL)
    else
      repo = ENV["DEV_IPA_REPO"].to_s.strip
      artifact = ENV["DEV_IPA_ARTIFACT"].to_s.strip
      artifact = "SoundCaptions-unsigned-ipa" if artifact.empty?
      die("DEV_IPA_REPO is required to download the unsigned IPA.") if repo.empty?
      gh_token = ENV["GH_SECRETS_TOKEN"].to_s
      die("GH_SECRETS_TOKEN is required to download the unsigned IPA.") if gh_token.empty?
      ok = system({ "GH_TOKEN" => gh_token }, "gh", "run", "download", ipa_run, "--repo", repo, "--name", artifact, "--dir", ipa_dir)
      die("Could not download artifact #{artifact} from #{repo} run #{ipa_run}.") unless ok
    end
    ipas = Dir[File.join(ipa_dir, "**", "*.ipa")]
    die("The downloaded artifact had no IPA.") if ipas.empty?
    key_pem = File.join(work, "sign.key")
    cert_pem = File.join(work, "sign.pem")
    ent_path = File.join(work, "ent.plist")
    sensitive.push(key_pem, cert_pem)
    write_key_pem(key, key_pem)
    write_cert_pem(x509, cert_pem)
    extract_entitlements(primary_profile, ent_path)
    dest = File.join(out, "SoundCaptions-dev.ipa")
    sign_ipa(ipas.first, key_pem, cert_pem, primary_profile, ent_path, dest, work)
    puts "signed IPA written (#{File.size(dest)} bytes)"
  end
rescue SystemExit
  warn "!!! A development certificate was created (id=#{created_id}) but the run did not finish. Check whether DEV_CERT_P12_* were stored." if created_id
  raise
ensure
  shred(*sensitive)
  # leave public output in `out`; wipe leftover private files in work except we may have unzip trees
  Dir[File.join(work, "*")].each do |path|
    next if File.directory?(path)
    next if path.end_with?(".ipa")
    shred(path)
  end
end
