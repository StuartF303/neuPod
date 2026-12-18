# SPDX-License-Identifier: MPL-2.0
# frozen_string_literal: true
#
# Reads from App Store Connect and Google Play for scripts/app/release (status, invite, feedback, preflight).
# Ruby's standard library only: no gems, so it runs without bundler. The keys are read from the paths in the
# environment (set by _lib.sh from ~/.neupod-signing/release.env) and never printed. Tester comments and
# crash logs are written only under the output folder given (outside the repository), never to stdout.
#
# API paths and fields: .claude/skills/neupod-release/reference/api-facts.md (checked 2026-12-17).

require 'json'
require 'net/http'
require 'openssl'
require 'base64'
require 'uri'
require 'time'
require 'fileutils'

module Stores
  APP_ID = ENV.fetch('APP_ID', 'net.stuartfraser.neupod')

  class ApiError < StandardError
    attr_reader :status, :code
    def initialize(status, code, title)
      @status = status
      @code = code
      super("HTTP #{status}#{code ? " #{code}" : ''}#{title ? ": #{title}" : ''}")
    end
  end

  def self.b64url(bytes) = Base64.urlsafe_encode64(bytes, padding: false)

  def self.jwt(header, payload)
    "#{b64url(JSON.generate(header))}.#{b64url(JSON.generate(payload))}"
  end

  # ES256 wants the raw 64-byte r||s, not OpenSSL's DER.
  def self.es256(key, data)
    der = key.sign(OpenSSL::Digest.new('SHA256'), data)
    r, s = OpenSSL::ASN1.decode(der).value.map { |i| i.value.to_s(2).rjust(32, "\0")[-32..] }
    r + s
  end

  def self.http(method, url, token: nil, body: nil, form: nil, timeout: 30)
    uri = URI(url)
    req = Net::HTTP.const_get(method.capitalize).new(uri)
    req['Authorization'] = "Bearer #{token}" if token
    if form
      req.set_form_data(form)
    elsif body
      req['Content-Type'] = 'application/json'
      req.body = JSON.generate(body)
    end
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: timeout, read_timeout: timeout) do |h|
      h.request(req)
    end
    parsed = res.body.to_s.empty? ? {} : (JSON.parse(res.body) rescue { 'raw' => res.body.to_s[0, 500] })
    unless res.code.to_i.between?(200, 299)
      err = parsed.is_a?(Hash) ? (parsed['errors']&.first || parsed['error']) : nil
      code = err.is_a?(Hash) ? (err['code'] || err['status']) : nil
      title = err.is_a?(Hash) ? (err['title'] || err['message']) : err
      raise ApiError.new(res.code.to_i, code, title)
    end
    parsed
  end

  # App Store Connect: the fastlane-format key file (key_id, issuer_id, key).
  class Apple
    BASE = 'https://api.appstoreconnect.apple.com'

    def initialize(path = ENV['ASC_API_KEY_JSON'])
      raise "no App Store Connect key file (ASC_API_KEY_JSON)" unless path && File.file?(path)
      k = JSON.parse(File.read(path))
      @key_id = k.fetch('key_id')
      @issuer = k['issuer_id']
      @key = OpenSSL::PKey::EC.new(k.fetch('key'))
    end

    def token
      return @token if @token && Time.now.to_i < @exp - 60
      now = Time.now.to_i
      @exp = now + 15 * 60
      payload = { iat: now, exp: @exp, aud: 'appstoreconnect-v1' }
      payload[:iss] = @issuer if @issuer
      payload[:sub] = 'user' unless @issuer # an individual key has no issuer
      data = Stores.jwt({ alg: 'ES256', kid: @key_id, typ: 'JWT' }, payload)
      @token = "#{data}.#{Stores.b64url(Stores.es256(@key, data))}"
    end

    def get(path, params = {})
      url = path.start_with?('http') ? path : "#{BASE}#{path}"
      url += "?#{URI.encode_www_form(params)}" unless params.empty?
      Stores.http('get', url, token: token)
    end

    def post(path, body) = Stores.http('post', "#{BASE}#{path}", token: token, body: body)

    # Every page of a list (links.next), with what was included.
    def all(path, params = {})
      data = []
      included = []
      res = get(path, params)
      loop do
        data.concat(Array(res['data']))
        included.concat(Array(res['included']))
        nxt = res.dig('links', 'next')
        break unless nxt
        res = get(nxt)
      end
      { 'data' => data, 'included' => included }
    end

    def app
      @app ||= begin
        apps = get('/v1/apps', 'filter[bundleId]' => APP_ID, 'fields[apps]' => 'bundleId,name')['data']
        raise "no app #{APP_ID} in App Store Connect (create the app record first)" if apps.empty?
        apps.first
      end
    end

    def builds(limit: 5, number: nil)
      params = {
        'filter[app]' => app['id'], 'sort' => '-uploadedDate', 'limit' => limit.to_s,
        'include' => 'buildBetaDetail,preReleaseVersion',
        'fields[builds]' => 'version,uploadedDate,expirationDate,expired,processingState,usesNonExemptEncryption,' \
                            'buildBetaDetail,preReleaseVersion',
        'fields[buildBetaDetails]' => 'internalBuildState,externalBuildState',
        'fields[preReleaseVersions]' => 'version'
      }
      params['filter[version]'] = number.to_s if number
      res = get('/v1/builds', params)
      inc = Array(res['included']).to_h { |i| ["#{i['type']}/#{i['id']}", i] }
      Array(res['data']).map do |b|
        a = b['attributes']
        bd = inc["buildBetaDetails/#{b.dig('relationships', 'buildBetaDetail', 'data', 'id')}"]
        pv = inc["preReleaseVersions/#{b.dig('relationships', 'preReleaseVersion', 'data', 'id')}"]
        {
          'id' => b['id'], 'build' => a['version'], 'version' => pv&.dig('attributes', 'version'),
          'uploaded' => a['uploadedDate'], 'expires' => a['expirationDate'], 'expired' => a['expired'],
          'processing' => a['processingState'], 'encryption' => a['usesNonExemptEncryption'],
          'internal' => bd&.dig('attributes', 'internalBuildState'),
          'external' => bd&.dig('attributes', 'externalBuildState')
        }
      end
    end

    def groups
      all('/v1/betaGroups', 'filter[app]' => app['id'], 'limit' => '200',
          'fields[betaGroups]' => 'name,isInternalGroup,hasAccessToAllBuilds,publicLinkEnabled,feedbackEnabled')['data']
    end

    # Tester states in a group (INVITED, ACCEPTED, INSTALLED, ...): counts only, no names.
    def group_tester_states(group_id)
      all("/v1/betaGroups/#{group_id}/betaTesters", 'limit' => '200', 'fields[betaTesters]' => 'state')['data']
        .map { |t| t.dig('attributes', 'state') || 'UNKNOWN' }.tally
    end
  end

  # Google: a service account JSON key (client_email, private_key, token_uri).
  class Google
    PUBLISHER = 'https://androidpublisher.googleapis.com/androidpublisher/v3/applications'
    REPORTING = 'https://playdeveloperreporting.googleapis.com/v1beta1'
    SCOPE_PUBLISH = 'https://www.googleapis.com/auth/androidpublisher'
    SCOPE_REPORT = 'https://www.googleapis.com/auth/playdeveloperreporting'

    def initialize(path = ENV['PLAY_JSON_KEY'])
      raise "no Play service account key (PLAY_JSON_KEY)" unless path && File.file?(path)
      @k = JSON.parse(File.read(path))
      @tokens = {}
    end

    def token(scope)
      @tokens[scope] ||= begin
        now = Time.now.to_i
        uri = @k['token_uri'] || 'https://oauth2.googleapis.com/token'
        data = Stores.jwt({ alg: 'RS256', typ: 'JWT' },
                          { iss: @k.fetch('client_email'), scope: scope, aud: uri, iat: now, exp: now + 3600 })
        sig = OpenSSL::PKey::RSA.new(@k.fetch('private_key')).sign(OpenSSL::Digest.new('SHA256'), data)
        Stores.http('post', uri, form: { 'grant_type' => 'urn:ietf:params:oauth:grant-type:jwt-bearer',
                                         'assertion' => "#{data}.#{Stores.b64url(sig)}" })['access_token']
      end
    end

    # A read-only look inside an edit, which is then deleted: nothing is committed.
    def with_edit
      t = token(SCOPE_PUBLISH)
      edit = Stores.http('post', "#{PUBLISHER}/#{APP_ID}/edits", token: t, body: {})
      begin
        yield ->(path) { Stores.http('get', "#{PUBLISHER}/#{APP_ID}/edits/#{edit['id']}/#{path}", token: t) }
      ensure
        begin
          Stores.http('delete', "#{PUBLISHER}/#{APP_ID}/edits/#{edit['id']}", token: t)
        rescue ApiError
          nil # edits expire by themselves
        end
      end
    end

    def tracks
      with_edit do |get|
        tracks = Array(get.call('tracks')['tracks'])
        groups = {}
        %w[internal alpha].each do |name|
          groups[name] = Array(get.call("testers/#{name}")['googleGroups']).size
        rescue ApiError
          groups[name] = nil
        end
        [tracks, groups]
      end
    end

    def report_get(path) = Stores.http('get', "#{REPORTING}/#{path}", token: token(SCOPE_REPORT))
    def report_post(path, body) = Stores.http('post', "#{REPORTING}/#{path}", token: token(SCOPE_REPORT), body: body)
  end

  # ---- commands -------------------------------------------------------------------------------------------

  def self.say(*l) = l.each { |s| puts "      #{s}" }

  def self.problem(e)
    case e
    when ApiError
      if e.code.to_s.include?('REQUIRED_AGREEMENTS')
        "#{e.message} (accept the agreement in App Store Connect > Business; Account Holder or Admin)"
      else
        e.message
      end
    when SocketError, Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNREFUSED, Errno::ECONNRESET
      "#{e.class}: #{e.message} (network: if curl works and Ruby hangs, check Little Snitch's rules for ruby)"
    when OpenSSL::SSL::SSLError
      "#{e.message} (set SSL_CERT_FILE=/opt/homebrew/etc/ca-certificates/cert.pem; never turn checks off)"
    else
      e.message
    end
  end

  # Can Ruby (not just curl) reach the hosts? Little Snitch can block Ruby alone.
  def self.reach
    hosts = %w[api.appstoreconnect.apple.com androidpublisher.googleapis.com playdeveloperreporting.googleapis.com
               oauth2.googleapis.com rubygems.org]
    bad = 0
    hosts.each do |h|
      Net::HTTP.start(h, 443, use_ssl: true, open_timeout: 10, read_timeout: 10) { |x| x.head('/') }
      puts "ok #{h}"
    rescue StandardError => e
      bad += 1
      puts "FAIL #{h}: #{problem(e)}"
    end
    exit(bad.zero? ? 0 : 1)
  end

  # Preflight: does the key work, does the app exist, are agreements in effect? Prints no values.
  def self.apple_check
    a = Apple.new
    a.app
    builds = a.builds(limit: 1)
    puts "ok App Store Connect: key accepted, app record found, #{builds.size} build(s) listed"
  rescue StandardError => e
    puts "FAIL App Store Connect: #{problem(e)}"
    exit 1
  end

  def self.google_check
    g = Google.new
    tracks, = g.tracks
    puts "ok Google Play: key accepted, #{tracks.size} track(s) readable"
  rescue StandardError => e
    msg = problem(e)
    msg += ' (no app yet? the first bundle may have to be uploaded by hand in Play Console)' if e.is_a?(ApiError) && e.status == 404
    puts "FAIL Google Play: #{msg}"
    exit 1
  end

  def self.days_left(iso)
    return nil unless iso
    ((Time.parse(iso) - Time.now) / 86_400).floor
  end

  def self.apple_status(json: false)
    a = Apple.new
    builds = a.builds(limit: 5)
    groups = a.groups.map do |g|
      states = begin
        a.group_tester_states(g['id'])
      rescue ApiError
        nil
      end
      { 'name' => g.dig('attributes', 'name'), 'internal' => g.dig('attributes', 'isInternalGroup'),
        'all_builds' => g.dig('attributes', 'hasAccessToAllBuilds'),
        'public_link' => g.dig('attributes', 'publicLinkEnabled'), 'testers' => states }
    end
    if json
      puts JSON.pretty_generate('builds' => builds, 'groups' => groups)
      return
    end
    puts 'TestFlight builds (newest first):'
    puts '  (none yet; Apple can take 5 minutes or more to list a new upload)' if builds.empty?
    builds.each do |b|
      left = days_left(b['expires'])
      flag = if b['expired'] then '  EXPIRED: testers can no longer open it'
             elsif left && left <= 14 then "  WARNING: expires in #{left} days; the app stops opening for testers"
             else ''
             end
      puts "  #{b['version']} (#{b['build']}): processing #{b['processing']}, internal #{b['internal'] || '-'}, " \
           "external #{b['external'] || '-'}, uploaded #{b['uploaded']&.slice(0, 10)}, " \
           "expires #{b['expires']&.slice(0, 10) || '-'}#{left ? " (#{left} days)" : ''}#{flag}"
      if b['internal'] == 'MISSING_EXPORT_COMPLIANCE'
        puts '    export compliance not answered: answer it in App Store Connect, or set ITSAppUsesNonExemptEncryption'
      end
    end
    puts 'TestFlight groups:'
    groups.each do |g|
      t = g['testers'] ? g['testers'].map { |k, v| "#{v} #{k.downcase}" }.join(', ') : 'tester count unavailable'
      puts "  #{g['name']}: #{g['internal'] ? 'internal' : 'external'}, " \
           "#{g['all_builds'] ? 'gets every build' : 'builds added by hand'}" \
           "#{g['public_link'] ? ', public link on' : ''}; #{t.empty? ? 'no testers' : t}"
    end
  rescue StandardError => e
    puts "App Store Connect: #{problem(e)}"
    exit 1
  end

  def self.google_status(json: false)
    tracks, groups = Google.new.tracks
    if json
      puts JSON.pretty_generate('tracks' => tracks, 'google_groups' => groups)
      return
    end
    puts 'Google Play tracks:'
    tracks.each do |t|
      name = t['track'] == 'alpha' ? 'alpha (closed testing)' : t['track']
      rel = Array(t['releases'])
      if rel.empty?
        puts "  #{name}: no release"
        next
      end
      rel.each do |r|
        frac = r['userFraction'] ? " to #{(r['userFraction'] * 100).round}%" : ''
        puts "  #{name}: #{r['name'] || '-'} versionCodes #{Array(r['versionCodes']).join(',')}, #{r['status']}#{frac}"
      end
    end
    groups.each { |k, v| puts "  #{k}: #{v.nil? ? 'tester Google Groups unreadable' : "#{v} Google Group(s)"} (email lists are only visible in Play Console)" }
    puts '  Play test builds do not expire.'
  rescue StandardError => e
    puts "Google Play: #{problem(e)}"
    exit 1
  end

  # External TestFlight testers by API. rows: JSON [{first_name,last_name,email}], group by name.
  # Internal testers must be App Store Connect users: they are added in App Store Connect, not here.
  def self.apple_invite(rows_file, group_name)
    a = Apple.new
    group = a.groups.find { |g| g.dig('attributes', 'name') == group_name }
    raise "no TestFlight group named #{group_name.inspect}" unless group
    raise "#{group_name} is an internal group: add internal testers in App Store Connect" if group.dig('attributes', 'isInternalGroup')
    JSON.parse(File.read(rows_file)).each do |r|
      a.post('/v1/betaTesters', { data: { type: 'betaTesters',
                                          attributes: { email: r['email'], firstName: r['first_name'], lastName: r['last_name'] },
                                          relationships: { betaGroups: { data: [{ type: 'betaGroups', id: group['id'] }] } } } })
      puts "invited #{r['masked']}"
    rescue ApiError => e
      puts e.status == 409 ? "already a tester: #{r['masked']} (use --resend to send the invitation again)" : "FAILED #{r['masked']}: #{e.message}"
    end
  end

  def self.apple_resend(email, masked)
    a = Apple.new
    t = a.get('/v1/betaTesters', 'filter[email]' => email, 'filter[apps]' => a.app['id'], 'fields[betaTesters]' => 'state')['data'].first
    raise "no tester #{masked} for this app" unless t
    a.post('/v1/betaTesterInvitations', { data: { type: 'betaTesterInvitations', relationships: {
             app: { data: { type: 'apps', id: a.app['id'] } }, betaTester: { data: { type: 'betaTesters', id: t['id'] } } } } })
    puts "invitation sent again to #{masked}"
  end

  def self.save(dir, name, obj)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "#{name}.json"), JSON.pretty_generate(obj))
  end

  def self.fetch_into(dir, name)
    save(dir, name, yield)
  rescue StandardError => e
    save(dir, name, { 'error' => problem(e) })
  end

  # Everything TestFlight has for one build, as raw JSON under out/apple (outside the repository).
  def self.apple_feedback(out, build_number)
    a = Apple.new
    dir = File.join(out, 'apple')
    build = a.builds(limit: 1, number: build_number).first
    save(dir, 'build', build || { 'error' => "build #{build_number} not found in App Store Connect" })
    return unless build
    app = a.app['id']
    filter = { 'filter[build]' => build['id'], 'limit' => '200' }
    fetch_into(dir, 'screenshot_submissions') { a.all("/v1/apps/#{app}/betaFeedbackScreenshotSubmissions", filter) }
    crashes = nil
    fetch_into(dir, 'crash_submissions') { crashes = a.all("/v1/apps/#{app}/betaFeedbackCrashSubmissions", filter) }
    Array(crashes&.dig('data')).each do |c|
      fetch_into(File.join(dir, 'crash_logs'), c['id']) { a.get("/v1/betaFeedbackCrashSubmissions/#{c['id']}/crashLog") }
    end
    fetch_into(dir, 'build_usages') { a.get("/v1/builds/#{build['id']}/metrics/betaBuildUsages") }
    fetch_into(dir, 'tester_usages') do
      a.get("/v1/apps/#{app}/metrics/betaTesterUsages", 'groupBy' => 'betaTesters', 'period' => 'P30D')
    end
    groups = a.groups
    save(dir, 'groups', groups.map do |g|
      states = (a.group_tester_states(g['id']) rescue nil)
      { 'id' => g['id'], 'name' => g.dig('attributes', 'name'), 'internal' => g.dig('attributes', 'isInternalGroup'),
        'testers' => states }
    end)
    groups.each do |g|
      fetch_into(dir, "group_#{g['id']}_tester_usages") do
        a.get("/v1/betaGroups/#{g['id']}/metrics/betaTesterUsages", 'groupBy' => 'betaTesters', 'period' => 'P30D')
      end
      next unless g.dig('attributes', 'publicLinkEnabled')
      fetch_into(dir, "group_#{g['id']}_public_link") { a.get("/v1/betaGroups/#{g['id']}/metrics/publicLinkUsages") }
    end
  end

  def self.ymd(t) = { year: t.year, month: t.month, day: t.day, timeZone: { id: 'America/Los_Angeles' } }

  # Crash and ANR rates for testers (userCohort APP_TESTERS) and the grouped errors, for one versionCode.
  def self.google_feedback(out, version_code, days)
    g = Google.new
    dir = File.join(out, 'google')
    pkg = "apps/#{APP_ID}"
    { 'crash_rate' => %w[crashRateMetricSet crashRate userPerceivedCrashRate],
      'anr_rate' => %w[anrRateMetricSet anrRate userPerceivedAnrRate] }.each do |name, (set, m1, m2)|
      fetch_into(dir, name) do
        fresh = g.report_get("#{pkg}/#{set}")
        latest = Array(fresh.dig('freshnessInfo', 'freshnesses')).find { |f| f['aggregationPeriod'] == 'DAILY' }
        last = latest ? latest['latestEndTime'] : nil
        stop = last ? Time.new(last['year'], last['month'], last['day']) : Time.now - 2 * 86_400
        g.report_post("#{pkg}/#{set}:query", {
                        timelineSpec: { aggregationPeriod: 'DAILY', startTime: ymd(stop - days * 86_400), endTime: ymd(stop) },
                        dimensions: ['versionCode'], metrics: [m1, m2, 'distinctUsers'],
                        filter: "versionCode = #{version_code}", userCohort: 'APP_TESTERS', pageSize: 100
                      })
      end
    end
    q = URI.encode_www_form('filter' => "versionCode = #{version_code}", 'pageSize' => '50')
    fetch_into(dir, 'error_issues') { g.report_get("#{pkg}/errorIssues:search?#{q}") }
    fetch_into(dir, 'error_reports') { g.report_get("#{pkg}/errorReports:search?#{q}") }
    fetch_into(dir, 'tracks') { tracks, groups = g.tracks; { 'tracks' => tracks, 'google_groups' => groups } }
  end
end

if $PROGRAM_NAME == __FILE__
  cmd, *args = ARGV
  case cmd
  when 'reach' then Stores.reach
  when 'apple-check' then Stores.apple_check
  when 'google-check' then Stores.google_check
  when 'apple-status' then Stores.apple_status(json: args.include?('--json'))
  when 'google-status' then Stores.google_status(json: args.include?('--json'))
  when 'apple-invite' then Stores.apple_invite(args[0], args[1])
  when 'apple-resend' then Stores.apple_resend(args[0], args[1])
  when 'apple-feedback' then Stores.apple_feedback(args[0], args[1])
  when 'google-feedback' then Stores.google_feedback(args[0], args[1], (args[2] || 14).to_i)
  else
    warn 'usage: stores.rb reach|apple-check|google-check|apple-status|google-status|apple-invite|apple-resend|' \
         'apple-feedback|google-feedback ...'
    exit 2
  end
end
