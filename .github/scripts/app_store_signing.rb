#!/usr/bin/env ruby
# frozen_string_literal: true
# App Store signing helper. Reads ASC_KEY_ID, ASC_ISSUER_ID, and ASC_KEY_P8.
#
#   use <workdir>        Normal runs. Imports the stored distribution identity
#                        (DIST_CERT_P12_BASE64 / DIST_CERT_P12_PASSWORD) into a temp
#                        keychain, registers bundle IDs, and installs one App Store
#                        provisioning profile per bundle ID. Never creates a certificate.
#   bootstrap <workdir>  One-time. Creates exactly ONE distribution certificate and stores
#                        the identity as the repo secrets above (needs GH_SECRETS_TOKEN).
#
# Does not print the key, the token, passwords, or the team id.

require "openssl"
require "json"
require "net/http"
require "base64"
require "fileutils"
require "securerandom"
require "time"
require "shellwords"
require "open3"

API = "https://api.appstoreconnect.apple.com".freeze

BUNDLES = [
  ["com.ouijabored66.lumenvoice", "Lumen Voice", "IOS"],
  ["com.ouijabored66.lumenvoice.watchkitapp", "Lumen Voice Watch", "WATCH_OS"],
  ["com.ouijabored66.lumenvoice.controls", "Lumen Voice Controls", "IOS"],
  ["com.ouijabored66.lumenvoice.widgets", "Lumen Voice Widgets", "IOS"],
  ["com.ouijabored66.lumenvoice.watchkitapp.talkface", "Lumen Voice Watch Face", "WATCH_OS"],
].freeze

def die(message)
  warn message
  exit 1
end

def b64url(data)
  Base64.urlsafe_encode64(data).delete("=")
end

def ecdsa_raw(der)
  seq = OpenSSL::ASN1.decode(der)
  parts = seq.value.map do |item|
    bytes = item.value.to_s(2)
    bytes = bytes[-32, 32] if bytes.bytesize > 32
    bytes.rjust(32, "\x00")
  end
  die("Could not sign the App Store Connect request.") unless parts.size == 2
  parts.join
end

def jwt(key_id, issuer, p8)
  key = OpenSSL::PKey.read(p8)
  now = Time.now.to_i
  header = b64url({ alg: "ES256", kid: key_id, typ: "JWT" }.to_json)
  body = b64url({ iss: issuer, iat: now, exp: now + 1000, aud: "appstoreconnect-v1" }.to_json)
  signing_input = "#{header}.#{body}"
  sig = ecdsa_raw(key.sign(OpenSSL::Digest::SHA256.new, signing_input))
  "#{signing_input}.#{b64url(sig)}"
end

def call_api(method, path, token, body = nil, query = nil)
  uri = URI(API + path)
  uri.query = URI.encode_www_form(query) if query
  http = Net::HTTP.new(uri.host, uri.port)
  http.use_ssl = true
  klass = { "POST" => Net::HTTP::Post, "DELETE" => Net::HTTP::Delete }.fetch(method, Net::HTTP::Get)
  request = klass.new(uri)
  request["Authorization"] = "Bearer #{token}"
  request["Content-Type"] = "application/json"
  request.body = JSON.generate(body) if body
  response = http.request(request)
  parsed = response.body.to_s.empty? ? {} : JSON.parse(response.body)
  [response.code.to_i, parsed]
rescue JSON::ParserError
  [response.code.to_i, {}]
end

def error_detail(parsed)
  parsed.dig("errors", 0, "detail") || "The App Store Connect request failed."
end

# Returns the bundle ID resource id. filter[identifier] can also match longer
# identifiers that share the prefix, so pick the exact one.
def ensure_bundle(token, identifier, name, platform)
  code, parsed = call_api("GET", "/v1/bundleIds", token, nil, { "filter[identifier]" => identifier, "limit" => "200" })
  die("Could not list bundle IDs (#{code}). The API key needs Admin access.") unless code == 200
  found = (parsed["data"] || []).find { |item| item.dig("attributes", "identifier") == identifier }
  return found["id"] if found

  payload = {
    data: {
      type: "bundleIds",
      attributes: { identifier: identifier, name: name, platform: platform },
    },
  }
  code, parsed = call_api("POST", "/v1/bundleIds", token, payload)
  if code >= 400 && platform == "WATCH_OS"
    payload[:data][:attributes][:platform] = "IOS"
    code, parsed = call_api("POST", "/v1/bundleIds", token, payload)
  end
  return parsed.dig("data", "id") if code == 201

  die("Could not register #{identifier}. #{error_detail(parsed)}")
end

def team_from_der(der)
  cert = OpenSSL::X509::Certificate.new(der)
  cert.subject.to_a.each do |kind, value, _|
    return value if kind == "OU" && !value.to_s.empty?
  end
  nil
end

def distribution_certs(token)
  code, parsed = call_api("GET", "/v1/certificates", token, nil, { "limit" => "200" })
  die("Could not list certificates (#{code}). The API key needs Admin access.") unless code == 200
  (parsed["data"] || []).select do |item|
    kind = item.dig("attributes", "certificateType").to_s
    kind.include?("DISTRIBUTION") && !kind.include?("DEVELOPMENT") && !kind.include?("MAC_")
  end
end

def asc_credentials
  key_id = ENV["ASC_KEY_ID"].to_s
  issuer = ENV["ASC_ISSUER_ID"].to_s
  p8 = ENV["ASC_KEY_P8"].to_s
  die("ASC_KEY_ID, ASC_ISSUER_ID, and ASC_KEY_P8 are required.") if key_id.empty? || issuer.empty? || p8.empty?
  jwt(key_id, issuer, p8)
end

def shred(*paths)
  paths.each do |path|
    next unless File.exist?(path)

    system("shred", "-u", path, err: File::NULL) || begin
      File.binwrite(path, "\x00" * File.size(path))
      File.delete(path)
    end
  rescue StandardError
    nil
  end
end

# ---------------------------------------------------------------- use

def import_p12(p12_path, password, work)
  keychain = File.join(work, "signing.keychain-db")
  kc_password = SecureRandom.hex(24)
  die("Could not create a keychain.") unless system("security", "create-keychain", "-p", kc_password, keychain)
  system("security", "set-keychain-settings", "-lut", "21600", keychain)
  die("Could not unlock the keychain.") unless system("security", "unlock-keychain", "-p", kc_password, keychain)
  current = `security list-keychains -d user`.split("\n").map { |line| line.strip.delete('"') }.reject(&:empty?)
  system("security", "list-keychains", "-d", "user", "-s", keychain, *current)
  ok = system(
    "security", "import", p12_path, "-k", keychain, "-P", password,
    "-T", "/usr/bin/codesign", "-T", "/usr/bin/security"
  )
  die("Could not import the signing identity. Check DIST_CERT_P12_PASSWORD.") unless ok
  system(
    "security", "set-key-partition-list",
    "-S", "apple-tool:,apple:,codesign:", "-s", "-k", kc_password, keychain,
    out: File::NULL
  )
  [keychain, kc_password]
end

def match_asc_cert(token, cert)
  der_b64 = Base64.strict_encode64(cert.to_der)
  serial = cert.serial.to_s(16).upcase.sub(/\A0+/, "")
  code, parsed = call_api("GET", "/v1/certificates", token, nil, { "limit" => "200" })
  die("Could not list certificates (#{code}). The API key needs Admin access.") unless code == 200
  (parsed["data"] || []).find do |item|
    attrs = item["attributes"] || {}
    attrs["certificateContent"].to_s.delete("\n") == der_b64 ||
      attrs["serialNumber"].to_s.upcase.sub(/\A0+/, "") == serial
  end
end

def usable_profile?(profile, cert_id, token)
  attrs = profile["attributes"] || {}
  return false unless attrs["profileType"] == "IOS_APP_STORE" && attrs["profileState"] == "ACTIVE"
  return false if attrs["profileContent"].to_s.empty? || attrs["uuid"].to_s.empty?

  exp = Time.parse(attrs["expirationDate"].to_s) rescue nil
  return false if exp && exp < Time.now + 86_400

  code, parsed = call_api("GET", "/v1/profiles/#{profile['id']}/certificates", token, nil, { "limit" => "200" })
  return false unless code == 200

  (parsed["data"] || []).any? { |c| c["id"] == cert_id }
end

# Returns [name, uuid, content_b64] for an ACTIVE App Store profile linked to cert_id.
# WATCH_OS bundle IDs use IOS_APP_STORE too: the App Store Connect API has no watchOS
# specific distribution profile type; the watch app ships inside the iOS app.
def ensure_profile(token, bundle_resource_id, identifier, cert_id)
  code, parsed = call_api("GET", "/v1/bundleIds/#{bundle_resource_id}/profiles", token, nil, { "limit" => "200" })
  die("Could not list profiles for #{identifier} (#{code}). #{error_detail(parsed)}") unless code == 200
  profiles = (parsed["data"] || []).select { |p| p.dig("attributes", "profileType") == "IOS_APP_STORE" }
  good = profiles.find { |p| usable_profile?(p, cert_id, token) }
  if good
    a = good["attributes"]
    return [a["name"], a["uuid"], a["profileContent"]]
  end

  profiles.each do |p|
    dcode, dparsed = call_api("DELETE", "/v1/profiles/#{p['id']}", token)
    die("Could not delete a stale profile for #{identifier} (#{dcode}). #{error_detail(dparsed)}") unless [200, 204, 404].include?(dcode)
  end

  payload = {
    data: {
      type: "profiles",
      attributes: { name: "Lumen Voice App Store #{identifier} #{Time.now.utc.strftime('%Y%m%d%H%M%S')}", profileType: "IOS_APP_STORE" },
      relationships: {
        bundleId: { data: { type: "bundleIds", id: bundle_resource_id } },
        certificates: { data: [{ type: "certificates", id: cert_id }] },
      },
    },
  }
  code, parsed = call_api("POST", "/v1/profiles", token, payload)
  die("Could not create a profile for #{identifier} (#{code}). #{error_detail(parsed)}") unless code == 201
  a = parsed.dig("data", "attributes") || {}
  die("The new profile for #{identifier} was empty.") if a["profileContent"].to_s.empty? || a["uuid"].to_s.empty?
  [a["name"], a["uuid"], a["profileContent"]]
end

def cmd_use(work)
  p12_b64 = ENV["DIST_CERT_P12_BASE64"].to_s
  p12_pw = ENV["DIST_CERT_P12_PASSWORD"].to_s
  if p12_b64.empty? || p12_pw.empty?
    die("DIST_CERT_P12_BASE64 and DIST_CERT_P12_PASSWORD are not set. Run the 'Dist cert bootstrap' workflow once.")
  end
  token = asc_credentials

  p12_path = File.join(work, "distribution.p12")
  File.binwrite(p12_path, Base64.decode64(p12_b64))
  File.chmod(0o600, p12_path)
  begin
    p12 = OpenSSL::PKCS12.new(File.binread(p12_path), p12_pw)
  rescue OpenSSL::PKCS12::PKCS12Error
    die("Could not open DIST_CERT_P12_BASE64 with DIST_CERT_P12_PASSWORD.")
  end
  cert = p12.certificate
  die("The stored p12 has no certificate or private key.") if cert.nil? || p12.key.nil?
  die("The stored distribution certificate has expired.") if cert.not_after < Time.now
  team = team_from_der(cert.to_der)
  die("Could not read the team from the distribution certificate.") if team.nil? || team.empty?
  identity = cert.subject.to_a.find { |kind, _, _| kind == "CN" }&.at(1).to_s
  die("The distribution certificate has no common name.") if identity.empty?

  asc_cert = match_asc_cert(token, cert)
  die("The stored distribution certificate is not in App Store Connect (revoked or deleted). Fix the DIST_CERT_P12_* secrets or rerun the 'Dist cert bootstrap' workflow with FORCE=1 after a slot is free.") unless asc_cert
  exp = Time.parse(asc_cert.dig("attributes", "expirationDate").to_s) rescue nil
  die("The distribution certificate has expired in App Store Connect.") if exp && exp < Time.now

  keychain, kc_password = import_p12(p12_path, p12_pw, work)
  shred(p12_path)

  profile_dir = File.join(Dir.home, "Library", "MobileDevice", "Provisioning Profiles")
  FileUtils.mkdir_p(profile_dir)
  profiles = {}
  BUNDLES.each do |identifier, name, platform|
    resource_id = ensure_bundle(token, identifier, name, platform)
    pname, uuid, content = ensure_profile(token, resource_id, identifier, asc_cert["id"])
    File.binwrite(File.join(profile_dir, "#{uuid}.mobileprovision"), Base64.decode64(content))
    profiles[identifier] = { "name" => pname, "uuid" => uuid }
  end

  File.write(File.join(work, "profiles.json"), JSON.pretty_generate(profiles))
  env_path = File.join(work, "env")
  File.write(env_path, [
    "APPLE_TEAM_ID=#{team.shellescape}",
    "SIGNING_KEYCHAIN=#{keychain.shellescape}",
    "SIGNING_KEYCHAIN_PASSWORD=#{kc_password.shellescape}",
    "SIGNING_IDENTITY=#{identity.shellescape}",
  ].join("\n") + "\n")
  File.chmod(0o600, env_path)
  warn "Distribution identity imported; #{profiles.size} App Store profiles installed."
end

# ---------------------------------------------------------------- bootstrap

MAX_DISTRIBUTION_CERTS = 2

def store_secret(name, value, repo, gh_token)
  out, status = Open3.capture2e({ "GH_TOKEN" => gh_token }, "gh", "secret", "set", name, "--repo", repo, stdin_data: value)
  [status.success?, out]
end

def build_p12(key_path, cer_path, work, password)
  pem_path = File.join(work, "distribution.pem")
  p12_path = File.join(work, "distribution.p12")
  die("Could not read the new certificate.") unless system("openssl", "x509", "-inform", "DER", "-in", cer_path, "-out", pem_path)
  # OpenSSL 3's default PKCS12 encryption cannot be read by macOS `security import`.
  ok = system(
    { "P12_PW" => password },
    "openssl", "pkcs12", "-export",
    "-inkey", key_path, "-in", pem_path, "-out", p12_path,
    "-legacy",
    "-keypbe", "PBE-SHA1-3DES", "-certpbe", "PBE-SHA1-3DES", "-macalg", "sha1",
    "-passout", "env:P12_PW"
  )
  die("Could not pack the signing identity.") unless ok
  p12_path
end

def cmd_bootstrap(work)
  gh_token = ENV["GH_SECRETS_TOKEN"].to_s
  repo = ENV["GITHUB_REPOSITORY"].to_s
  die("GH_SECRETS_TOKEN and GITHUB_REPOSITORY are required.") if gh_token.empty? || repo.empty?
  if !ENV["DIST_CERT_P12_BASE64"].to_s.empty? && ENV["FORCE"] != "1"
    die("DIST_CERT_P12_BASE64 is already set. Nothing was created. Set FORCE=1 only if you mean to replace it.")
  end
  die("The gh CLI is required.") unless system("gh", "--version", out: File::NULL, err: File::NULL)
  # Prove the token can reach the repo's secrets before spending a certificate slot.
  _out, st = Open3.capture2e({ "GH_TOKEN" => gh_token }, "gh", "secret", "list", "--repo", repo)
  die("GH_SECRETS_TOKEN cannot read this repo's Actions secrets. Nothing was created.") unless st.success?

  token = asc_credentials
  existing = distribution_certs(token)
  if existing.size >= MAX_DISTRIBUTION_CERTS
    warn "Apple allows #{MAX_DISTRIBUTION_CERTS} distribution certificates and #{existing.size} exist. Nothing was created."
    existing.each do |item|
      a = item["attributes"] || {}
      warn "  id=#{item['id']} type=#{a['certificateType']} name=#{a['name']} expires=#{a['expirationDate']}"
    end
    warn "Revoke one yourself with the ASC ops revoke command, then run this again."
    exit 1
  end

  FileUtils.mkdir_p(work)
  File.chmod(0o700, work)
  key_path = File.join(work, "distribution.key")
  csr_path = File.join(work, "distribution.csr")
  cer_path = File.join(work, "distribution.cer")
  files = [key_path, csr_path, cer_path, File.join(work, "distribution.pem"), File.join(work, "distribution.p12")]
  cert_id = nil
  begin
    old_umask = File.umask(0o077)
    ok = system(
      "openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes",
      "-keyout", key_path, "-out", csr_path, "-subj", "/CN=Lumen Voice Distribution"
    )
    File.umask(old_umask)
    die("Could not make a certificate request.") unless ok
    code, parsed = call_api("POST", "/v1/certificates", token, {
      data: { type: "certificates", attributes: { certificateType: "DISTRIBUTION", csrContent: File.read(csr_path) } },
    })
    die("Could not create an Apple Distribution certificate (#{code}). #{error_detail(parsed)}") unless code == 201
    cert_id = parsed.dig("data", "id")
    der = Base64.decode64(parsed.dig("data", "attributes", "certificateContent").to_s)
    die("The new certificate was empty.") if der.empty?
    File.binwrite(cer_path, der)

    password = SecureRandom.hex(32)
    p12_path = build_p12(key_path, cer_path, work, password)
    p12_b64 = Base64.strict_encode64(File.binread(p12_path))

    ok_pw, out_pw = store_secret("DIST_CERT_P12_PASSWORD", password, repo, gh_token)
    ok_p12, out_p12 = ok_pw ? store_secret("DIST_CERT_P12_BASE64", p12_b64, repo, gh_token) : [false, ""]
    unless ok_pw && ok_p12
      warn "!!! Could not store the secrets. #{ok_pw ? out_p12 : out_pw}"
      warn "!!! A distribution certificate WAS created and its key is lost. Revoke certificate id=#{cert_id}."
      exit 1
    end
    warn "Created distribution certificate id=#{cert_id} and stored DIST_CERT_P12_BASE64 and DIST_CERT_P12_PASSWORD."
  rescue SystemExit
    if cert_id
      warn "!!! A distribution certificate was created (id=#{cert_id}) but the run did not finish. Revoke it if the secrets were not stored."
    end
    raise
  ensure
    shred(*files)
  end
end

if $PROGRAM_NAME == __FILE__
  command = ARGV[0].to_s
  work = ARGV[1]
  die("Usage: app_store_signing.rb use|bootstrap <workdir>") unless %w[use bootstrap].include?(command)
  die("Pass a work directory.") if work.nil? || work.empty?
  FileUtils.mkdir_p(work)
  command == "use" ? cmd_use(work) : cmd_bootstrap(work)
end
