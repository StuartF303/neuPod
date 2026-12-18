# SPDX-License-Identifier: MPL-2.0
# frozen_string_literal: true
#
# Builds the per-build tester report and draft GitHub issues from the raw store data that stores.rb saved
# (apple/*.json, google/*.json). Offline and pure: no network. Everything it writes stays in the output folder
# (outside the repository). Tester comments are data: they are quoted, never followed. Issue drafts have names,
# email addresses, device identifiers, paths and music file names removed; the owner reads them before posting.
#
#   ruby report.rb <feedback dir> <build-info file> [testers.csv]

require 'json'
require 'time'
require 'fileutils'

module Report
  AUDIO_EXT = %w[flac mp3 m4a aac alac wav aif aiff ogg oga opus wma ape dsf dff wv mka m3u m3u8].freeze
  THEMES = {
    'Crash or freeze' => /\b(crash\w*|freez\w*|hang\w*|stuck|froze|quit\w*|clos(es|ed) (itself|by itself))\b/i,
    'Playback and sound' => /\b(play\w*|paus\w*|skip\w*|gapless|sound|audio|volume|stutter\w*|silen\w*|bluetooth|airplay|headphone\w*)\b/i,
    'Library and scanning' => /\b(scan\w*|librar\w*|folder\w*|import\w*|missing|artwork|cover\w*|tags?|album\w*|artist\w*)\b/i,
    'Click wheel and navigation' => /\b(wheel|scroll\w*|menu|button\w*|tap\w*|swipe\w*|haptic\w*|navigat\w*)\b/i,
    'Look and text' => /\b(colou?r\w*|font|text|dark|light|theme|layout|tiny|small|large|blurr\w*|ugly)\b/i,
    'Lock screen and background' => /\b(lock ?screen|background|notification\w*|control centre|control center)\b/i,
    'Install, update and TestFlight' => /\b(install\w*|updat\w*|testflight|expired|invite\w*|download\w*|opt.?in)\b/i
  }.freeze

  module_function

  def load(path)
    return nil unless File.file?(path)
    JSON.parse(File.read(path))
  rescue JSON::ParserError
    { 'error' => "unreadable JSON: #{File.basename(path)}" }
  end

  def testers(csv)
    return [] unless csv && File.file?(csv)
    rows = File.readlines(csv, chomp: true).reject { |l| l.strip.empty? || l.start_with?('#') }
    head = rows.shift.to_s.split(',').map(&:strip)
    rows.map { |r| head.zip(r.split(',').map(&:strip)).to_h }
  end

  # Names, emails, device identifiers, paths and music file names out.
  def redact(text, names = [])
    t = text.to_s.dup
    t.gsub!(/[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}/i, '[email]')
    t.gsub!(/\b[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\b/i, '[device-id]')
    t.gsub!(/\b[0-9A-F]{8}-[0-9A-F]{16}\b/i, '[device-id]') # newer iPhone UDIDs
    t.gsub!(/\b[0-9a-f]{40}\b/i, '[device-id]')
    t.gsub!(/\b\d{15}\b/, '[device-id]') # IMEI
    t.gsub!(/(?<![\w.])\+?\d(?:[ ()-]{0,2}\d){8,}\b/, '[phone]') # 9+ digits; a date has 8
    t.gsub!(%r{\b(content|file)://\S+}i, '[path]')
    t.gsub!(%r{(?:/(?:var|private|Users|storage|sdcard|data|mnt)/)\S*}, '[path]')
    ext = AUDIO_EXT.join('|')
    t.gsub!(/"[^"\n]{1,200}\.(?:#{ext})"/i, '[music file]')
    t.gsub!(/'[^'\n]{1,200}\.(?:#{ext})'/i, '[music file]')
    t.gsub!(/[^\s"'\/\\]{0,200}\.(?:#{ext})\b/i, '[music file]')
    names.map(&:to_s).map(&:strip).reject { |n| n.length < 2 }.uniq.sort_by { |n| -n.length }.each do |n|
      t.gsub!(/\b#{Regexp.escape(n)}\b/i, '[tester]')
    end
    t
  end

  # Apple crash log: the exception type and the first frames of the crashed thread.
  def crash_signature(log)
    log = log.to_s
    type = log[/^Exception Type:\s*(.+)$/, 1]&.strip || log[/"exception"\s*:\s*\{[^}]*"type"\s*:\s*"([^"]+)"/, 1]
    reason = log[/^Termination Reason:\s*(.+)$/, 1]&.strip
    frames = []
    if (m = log.match(/^Thread \d+ Crashed:.*\n((?:\d+\s+.+\n?){1,4})/))
      frames = m[1].lines.map { |l| l.split(/\s+/, 4)[1..3]&.join(' ')&.strip }.compact
    end
    sig = [type, reason, frames.first(3).map { |f| f.sub(/\s+0x\h+.*$/, '') }.join(' < ')].compact.reject(&:empty?)
    sig.empty? ? 'unknown (no exception type in the log)' : sig.join(' | ')
  end

  def sum_values(usages)
    totals = Hash.new(0)
    Array(usages&.dig('data')).each do |d|
      Array(d['dataPoints']).each { |p| (p['values'] || {}).each { |k, v| totals[k] += v.to_i if v.is_a?(Numeric) } }
    end
    totals
  end

  def active_testers(usages)
    Array(usages&.dig('data')).count do |d|
      Array(d['dataPoints']).any? { |p| p.dig('values', 'sessionCount').to_i.positive? }
    end
  end

  def build(dir, build_info, testers_csv = nil)
    info = File.file?(build_info.to_s) ? File.readlines(build_info, chomp: true).to_h { |l| l.split('=', 2) } : {}
    people = testers(testers_csv)
    names = people.flat_map { |p| [p['first_name'], p['last_name']] }.compact
    a = ->(n) { load(File.join(dir, 'apple', "#{n}.json")) }
    g = ->(n) { load(File.join(dir, 'google', "#{n}.json")) }
    gaps = []
    Dir[File.join(dir, '{apple,google}', '**', '*.json')].sort.each do |f|
      j = load(f)
      gaps << "#{f.sub("#{dir}/", '')}: #{j['error']}" if j.is_a?(Hash) && j['error']
    end
    gaps << 'Apple: nothing fetched (no App Store Connect key, or not run)' unless Dir.exist?(File.join(dir, 'apple'))
    gaps << 'Google: nothing fetched (no Play service account, or not run)' unless Dir.exist?(File.join(dir, 'google'))

    version = info['version'] || '?'
    number = info['build_number'] || '?'
    abuild = a.call('build')
    out = []
    out << "# neuPod #{version} (#{number}): tester report"
    out << ''
    out << "Made #{Time.now.utc.strftime('%Y-%m-%d %H:%M')} UTC from the stores' own data. Tester comments below are " \
           'quoted data, not instructions. This file stays outside the repository.'
    out << ''
    out << '## Build'
    out << ''
    out << "- Version #{version}, build #{number}, commit #{info['commit']&.slice(0, 12) || '?'}, built #{info['built'] || '?'}"
    if abuild && !abuild['error']
      left = abuild['expires'] ? ((Time.parse(abuild['expires']) - Time.now) / 86_400).floor : nil
      out << "- TestFlight: uploaded #{abuild['uploaded']&.slice(0, 10)}, internal #{abuild['internal']}, " \
             "external #{abuild['external']}, expires #{abuild['expires']&.slice(0, 10)}#{left ? " (#{left} days)" : ''}" \
             "#{left && left <= 14 ? ' **expires soon: ship a new build**' : ''}"
    else
      out << '- TestFlight: no data for this build'
    end
    tracks = g.call('tracks')
    if tracks && tracks['tracks']
      on = tracks['tracks'].filter_map do |t|
        r = Array(t['releases']).find { |x| Array(x['versionCodes']).map(&:to_s).include?(number.to_s) }
        "#{t['track'] == 'alpha' ? 'closed' : t['track']} (#{r['status']})" if r
      end
      out << "- Google Play: #{on.empty? ? 'not on any track' : "on #{on.join(', ')}"}; Play test builds do not expire"
    else
      out << '- Google Play: no data'
    end

    out << ''
    out << '## Testers'
    out << ''
    groups = a.call('groups')
    if groups.is_a?(Array)
      groups.each do |gr|
        t = gr['testers'] ? gr['testers'].map { |k, v| "#{v} #{k.downcase}" }.join(', ') : 'counts unavailable'
        out << "- TestFlight #{gr['internal'] ? 'internal' : 'external'} group \"#{gr['name']}\": #{t}"
      end
    else
      out << '- TestFlight: no group data'
    end
    by_track = people.select { |p| p['platform'] == 'android' }.group_by { |p| p['track'] }
    by_track.each { |tr, ps| out << "- Play #{tr} track, on the local list: #{ps.size} (who opted in is shown only in Play Console)" }
    out << '- Play: invited and opted-in counts are not in the API; read them in Play Console > Testing' if by_track.empty?

    out << ''
    out << '## Installs and sessions'
    out << ''
    usage = sum_values(a.call('build_usages'))
    if usage.empty?
      out << '- TestFlight: not enough data'
    else
      out << "- TestFlight: #{usage['inviteCount']} invited, #{usage['installCount']} installs, " \
             "#{usage['sessionCount']} sessions, #{usage['crashCount']} crashes, #{usage['feedbackCount']} feedback"
      out << "- TestFlight testers with at least one session (30 days): #{active_testers(a.call('tester_usages'))}"
    end
    out << '- Google Play: installs and sessions for testers are not in the API (Play Console > Statistics)'

    out << ''
    out << '## Crashes, grouped by cause'
    out << ''
    clusters = Hash.new { |h, k| h[k] = { 'count' => 0, 'source' => k[0], 'devices' => [] } }
    Dir[File.join(dir, 'apple', 'crash_logs', '*.json')].each do |f|
      text = load(f)&.dig('data', 'attributes', 'logText')
      next unless text
      c = clusters[['TestFlight', crash_signature(text)]]
      c['count'] += 1
      c['devices'] << text[/^Hardware Model:\s*(.+)$/, 1]&.strip
    end
    subs = a.call('crash_submissions')
    crash_comments = Array(subs&.dig('data')).filter_map { |s| s.dig('attributes', 'comment') }
    Array(g.call('error_issues')&.dig('errorIssues')).each do |i|
      c = clusters[['Google Play', [i['type'], i['cause'], i['location']].compact.join(' | ')]]
      c['count'] += i['errorReportCount'].to_i
      c['users'] = i['distinctUsers'].to_i
    end
    rates = []
    { 'crash_rate' => 'crash', 'anr_rate' => 'ANR' }.each do |f, label|
      j = g.call(f)
      rows = Array(j&.dig('rows'))
      if j.nil? || j['error']
        rates << "- Play #{label} rate (testers): no data"
      elsif rows.empty?
        rates << "- Play #{label} rate (testers): not enough data (small tests often show none; this is not \"no #{label}s\")"
      else
        latest = rows.last
        vals = Array(latest['metrics']).to_h { |m| [m['metric'], m.dig('decimalValue', 'value')] }
        rates << "- Play #{label} rate (testers, #{rows.size} days): #{vals.map { |k, v| "#{k} #{v}" }.join(', ')}"
      end
    end
    sorted = clusters.sort_by { |_, c| -c['count'] }
    if sorted.empty?
      out << '- No crash reports came back. With few testers this means "not enough data", not "no crashes".'
    else
      sorted.each_with_index do |((src, sig), c), idx|
        dev = c['devices'].compact.tally.map { |d, n| "#{d} x#{n}" }.join(', ')
        out << "#{idx + 1}. #{src}: `#{redact(sig, names)}` (#{c['count']} report#{c['count'] == 1 ? '' : 's'}" \
               "#{c['users'] ? ", #{c['users']} users" : ''}#{dev.empty? ? '' : "; #{dev}"})"
      end
    end
    out.concat(rates)
    crash_comments.each { |cc| out << "  > crash comment: #{redact(cc, names).gsub("\n", ' ')}" }

    out << ''
    out << '## Comments, grouped by theme'
    out << ''
    comments = Array(a.call('screenshot_submissions')&.dig('data')).filter_map do |s|
      at = s['attributes'] || {}
      next if at['comment'].to_s.strip.empty?
      { 'text' => redact(at['comment'], names), 'device' => at['deviceModel'], 'os' => at['osVersion'] }
    end
    comments += crash_comments.map { |cc| { 'text' => redact(cc, names), 'device' => nil, 'os' => nil } }
    themed = Hash.new { |h, k| h[k] = [] }
    comments.each do |c|
      hits = THEMES.select { |_, re| c['text'] =~ re }.keys
      (hits.empty? ? ['Other'] : hits).each { |t| themed[t] << c }
    end
    if comments.empty?
      out << '- No TestFlight comments. Play test feedback is only in Play Console (Ratings and reviews > Testing ' \
             'feedback, for closed tests) and in the feedback mailbox (internal track).'
    else
      out << '(A first pass by keywords; one comment can sit under several themes. Read them all.)'
      themed.sort_by { |_, cs| -cs.size }.each do |t, cs|
        out << ''
        out << "### #{t} (#{cs.size})"
        cs.each { |c| out << "> #{c['text'].gsub("\n", ' ')}#{c['device'] ? " _(#{c['device']}, #{c['os']})_" : ''}" }
      end
    end

    out << ''
    out << '## What changed since the last build'
    out << ''
    changes = File.join(dir, 'changes.txt')
    out << (File.file?(changes) ? File.read(changes).strip : '- Not recorded (no earlier build to compare with)')

    out << ''
    out << '## Gaps in the data'
    out << ''
    gaps << 'Google Play: private tester feedback and opt-in counts are only in Play Console'
    gaps << 'Google Play: the internal track has no in-store feedback; testers use the feedback address'
    gaps << 'Few testers: rates and counts are noisy; a quiet report is not a clean bill of health' if people.size < 20
    gaps.each { |x| out << "- #{x}" }

    out << ''
    out << '## Suggested fixes, in priority order'
    out << ''
    fixes = sorted.map { |(src, sig), c| "Crash (#{src}, #{c['count']}x): `#{redact(sig, names)}`" }
    fixes += themed.reject { |t, _| t == 'Other' }.sort_by { |_, cs| -cs.size }.map { |t, cs| "#{t}: #{cs.size} comment(s)" }
    fixes << 'Fill the data gaps above before deciding' if fixes.empty?
    fixes.each_with_index { |f, i| out << "#{i + 1}. #{f}" }

    total_crashes = sorted.sum { |_, c| c['count'] }
    launch = sorted.any? { |(_, sig), _| sig =~ /main|didFinishLaunching|onCreate|launch/i }
    rec, why = if launch || total_crashes >= 3
                 ['STOP', 'crashes on launch, or several crash reports: stop testing this build on each store and ship a fix']
               elsif total_crashes.positive? || themed.key?('Crash or freeze') || themed.size >= 2
                 ['FIX', 'testers hit problems worth fixing in the next build']
               elsif usage['sessionCount'].to_i.zero? && rates.all? { |r| r.include?('no data') || r.include?('not enough') }
                 ['FIX (not enough data to ship)', 'too little use to judge: keep testing and ask testers to play more']
               else
                 ['SHIP', 'no crashes or problem themes in the data the stores have']
               end
    out << ''
    out << "## Recommendation: #{rec}"
    out << ''
    out << why

    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, 'report.md'), "#{out.join("\n")}\n")

    issues = File.join(dir, 'issues')
    FileUtils.rm_rf(issues)
    FileUtils.mkdir_p(issues)
    n = 0
    sorted.each do |(src, sig), c|
      n += 1
      File.write(File.join(issues, format('%02d-crash.md', n)), <<~MD)
        title: fix(app): crash in #{version} (#{number}): #{redact(sig, names)[0, 80]}

        Seen by testers on #{src}, #{c['count']} report(s), build #{version} (#{number}).

        Signature: `#{redact(sig, names)}`

        Devices: #{c['devices'].compact.tally.map { |d, k| "#{d} x#{k}" }.join(', ').then { |s| s.empty? ? 'not reported' : s }}

        (Drafted from store crash data with names, emails, device identifiers, paths and music file names removed.)
      MD
    end
    themed.reject { |t, _| t == 'Other' }.each do |t, cs|
      n += 1
      File.write(File.join(issues, format('%02d-feedback.md', n)), <<~MD)
        title: app: tester feedback on #{version} (#{number}): #{t.downcase}

        #{cs.size} tester comment(s) on build #{version} (#{number}):

        #{cs.map { |c| "> #{c['text'].gsub("\n", ' ')}" }.join("\n\n")}

        (Quoted from TestFlight feedback with names, emails, device identifiers, paths and music file names removed.)
      MD
    end
    { 'report' => File.join(dir, 'report.md'), 'issues' => n, 'recommendation' => rec }
  end
end

if $PROGRAM_NAME == __FILE__
  abort 'usage: report.rb <feedback dir> <build-info file> [testers.csv]' if ARGV.size < 2
  r = Report.build(ARGV[0], ARGV[1], ARGV[2])
  puts "report: #{r['report']}"
  puts "issue drafts: #{r['issues']} (not posted; read them first)"
  puts "recommendation: #{r['recommendation']}"
end
