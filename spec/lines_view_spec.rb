# frozen_string_literal: true

# The --lines output.
RSpec.describe ClaudeLimitWatch::LinesView do
  let(:m) { described_class }

  describe '.format_line' do
    def fields(util, rate, reset_min, week: nil)
      history = (5..60).step(5).map { |min| { t: NOW - (min * 60), util: util - (min * rate) } }
      p = ClaudeLimitWatch::Projection.project(history, NOW, util, NOW + (reset_min * 60), rate_window: 30)
      ClaudeLimitWatch::LinesView.format_line(NOW, p, week).split('|').map(&:strip)
    end

    it 'formats an OK line, with a dash for a reading without the 7-day usage' do
      expect(fields(50.0, 0.2, 100))
        .to eq(['08:00', 'OK', '3:20 of 5:00', '09:40', '50%', '-', '12.0%/h (avg 15.0)', '0.4x',
          '~30% left at reset'])
    end

    it 'formats a WARN line' do
      f = fields(50.0, 0.6, 100)
      expect(f[1]).to eq('WARN')
      expect(f[8]).to eq('LIMIT at 09:23 (in 1:23), 0:17 before reset')
    end

    it 'shows times in local time, or UTC with --utc' do
      in_zone('Asia/Singapore') do
        expect(fields(50.0, 0.6, 100).values_at(0, 3, 8))
          .to eq(['16:00', '17:40', 'LIMIT at 17:23 (in 1:23), 0:17 before reset'])
        ClaudeLimitWatch::Format.utc = true
        expect(fields(50.0, 0.6, 100).values_at(0, 3, 8))
          .to eq(['08:00', '09:40', 'LIMIT at 09:23 (in 1:23), 0:17 before reset'])
      end
    end

    it 'formats a line with no rate yet, at the start of a window' do
      p = ClaudeLimitWatch::Projection.project([], NOW, 0.0, NOW + (300 * 60), rate_window: 30)
      expect(m.format_line(NOW, p).split('|').map(&:strip))
        .to eq(['08:00', 'OK', '0:00 of 5:00', '13:00', '0%', '-', 'rate n/a', 'n/a', 'not rising'])
    end

    it 'formats a line at the limit' do
      f = fields(100.0, 0.5, 30)
      expect(f[1]).to eq('URGENT')
      expect(f[8]).to eq('AT LIMIT, resets in 0:30')
    end

    it 'shows the 7-day usage' do
      expect(fields(50.0, 0.2, 100, week: { util: 85.0, resets: NOW + 86_400 })[5]).to eq('85%')
    end

    it 'gives the 7-day limit as the outlook when it is reached, since the 5-hour one does not matter' do
      week = { util: 100.0, resets: NOW + (27 * 3600) + 600, locked: true } # Sat 11:10
      f = fields(50.0, 0.2, 100, week: week)
      expect(f.values_at(1, 5, 8)).to eq(['URGENT', '100%', '7-DAY LIMIT, resets Sat 11:10 (in 27h 10m)'])
    end
  end

  describe '.idle_line' do
    let(:rec) { { t: NOW, util: 3.0 } }

    it 'shows the 7-day usage with no active 5-hour window' do
      expect(m.idle_line(rec, nil)).to eq('08:00 | no active 5-hour window (3% used)')
      expect(m.idle_line(rec, { util: 85.0, resets: NOW + 3600, locked: false }))
        .to eq('08:00 | no active 5-hour window (3% used) · 7-day 85%')
    end

    it 'says so, in red, at the 7-day limit' do
      with_colors
      expect(m.idle_line(rec, { util: 100.0, resets: NOW + (27 * 3600) + 600, locked: true }))
        .to eq("\e[38;5;196m08:00 | no active 5-hour window (3% used), " \
               "7-DAY LIMIT, resets Sat 11:10 (in 27h 10m)\e[0m")
    end
  end

  describe '.stale_line' do
    it 'warns in yellow when colors are on' do
      with_colors
      expect(m.stale_line(NOW, NOW - 900, nil, record: true))
        .to eq("\e[38;5;136m08:00 | no new readings for 15m. Restart the viewer, or see recorder.log\e[0m")
    end

    it 'adds no hint when there is none' do
      expect(m.stale_line(NOW, NOW - 900, nil, record: false)).to eq('08:00 | no new readings for 15m.')
    end

    it 'gives the gap to the nearest minute, as the panel does' do
      expect(m.stale_line(NOW, NOW - 228, nil, record: false)).to eq('08:00 | no new readings for 4m.')
      expect(m.stale_line(NOW, NOW - 948, nil, record: false)).to eq('08:00 | no new readings for 16m.')
    end
  end

  describe '.intro' do
    def intro(pid, message)
      plain(ClaudeLimitWatch::LinesView.intro(45, pid, message))
    end

    it 'starts with the recorder message, then says the recorder keeps running' do
      lines = intro(4321, 'Started the recorder')
      expect(lines[0]).to eq('Started the recorder')
      expect(lines[1])
        .to end_with('burn rate over the last 45m. Ctrl-C to quit (the recorder keeps running).')
      expect(lines[2]).to eq(ClaudeLimitWatch::VERSION_LINE)
      expect(lines[3]).to start_with('Time  | Level')
    end

    it 'says when times are in UTC' do
      expect(intro(nil, 'x')[1]).not_to include('UTC')
      ClaudeLimitWatch::Format.utc = true
      expect(intro(nil, 'x')[1]).to include('burn rate over the last 45m. Times are in UTC. Ctrl-C to quit.')
    end

    it "doesn't say the recorder keeps running when none is" do
      expect(intro(nil, "Couldn't start the recorder")[1]).to end_with('Ctrl-C to quit.')
    end
  end

  describe '.run' do
    # Runs a pass of the loop for each of passes, the records it sees, at
    # 08:15; asking for records after the last pass ends it.
    def run_passes(*passes, record:, pid:)
      cache = double
      allow(cache).to receive(:records) { passes.empty? ? raise(StopIteration) : passes.shift }
      allow(ClaudeLimitWatch::History::Cache).to receive(:new).and_return(cache)
      allow(ClaudeLimitWatch::Recorder).to receive(:pid).and_return(pid)
      allow(Time).to receive(:now).and_return(NOW + 900)
      allow(described_class).to receive(:sleep)
      plain(capture_lines { described_class.run(30, pid, 'recorder message', record: record) })
    end

    def run_once(record:, pid:, records: window_records)
      run_passes(records, record: record, pid: pid)
    end

    def readings(lines)
      lines.grep(/\A\d\d:\d\d \| (OK|WARN|URGENT)/)
    end

    def capture_lines
      saved = $stdout
      $stdout = StringIO.new
      yield
      $stdout.string.lines.map(&:chomp)
    ensure
      $stdout = saved
    end

    it 'prints the intro, the readings, then that they stopped, with what to do' do
      lines = run_once(record: true, pid: nil)
      expect(lines.first).to eq('recorder message')
      expect(readings(lines).size).to eq(window_records.size)
      expect(lines.last).to eq('08:15 | no new readings for 15m. Restart the viewer, or see recorder.log')
    end

    it 'shows the readings and the warning in UTC with --utc' do
      ClaudeLimitWatch::Format.utc = true
      in_zone('Asia/Singapore') do
        lines = run_once(record: true, pid: nil)
        expect(readings(lines).last).to start_with('08:00 |')
        expect(lines.last).to start_with('08:15 | no new readings')
      end
    end

    it 'shows the 7-day usage as the panel does: not once its window has reset, or without a reset time' do
      [NOW - (300 * 60), nil].each do |resets_7d| # reset before every reading; 100% would otherwise be URGENT
        records = with_week(window_records, 100.0, resets: resets_7d)
        lines = readings(run_once(record: false, pid: nil, records: records))
        expect(lines.map { |l| l.split(' | ')[5] }.uniq).to eq(['   -'])
        expect(lines.grep(/7-DAY/)).to be_empty
      end
      records = with_week(window_records, 100.0)
      locked = run_once(record: false, pid: nil, records: records).grep(/URGENT .* 7-DAY LIMIT/)
      expect(locked.size).to eq(window_records.size)
    end

    it 'shows a failed check after the readings' do
      lines = run_once(record: false, pid: nil, records: window_records + [error_record(NOW + 60)])
      expect(readings(lines).size).to eq(window_records.size)
      expect(lines.last(2))
        .to eq(['08:01 | no reading: HTTP 429 from usage endpoint', '08:15 | no new readings for 14m.'])
    end

    it 'starts at a latest reading with no active window, and shows it' do
      lines = run_once(record: false, pid: nil, records: window_records + [idle_record(NOW + 120, 3.0)])
      expect(lines.last(3)).to eq([m.header(30),
        '08:02 | no active 5-hour window (3% used)', '08:15 | no new readings for 13m.'])
    end

    it 'starts after the last reading when none has a reset time' do
      records = [idle_record(NOW - 600, 3.0, resets: nil), idle_record(NOW - 300, 3.0, resets: nil)]
      lines = run_once(record: false, pid: nil, records: records)
      expect(lines.drop(m.intro(30, nil, 'x').size))
        .to eq(['08:15 | no new readings for 20m.'])
    end

    context 'with two 5-hour windows' do
      let(:first) { window_records(now: NOW - 6000) }               # 03:05 to 06:20, ends at 08:00
      let(:second) { window_records(now: NOW + 600, elapsed: 15) } # 08:00 to 08:10, ends at 12:55

      # The lines after the intro.
      def body(lines)
        lines.drop(m.intro(30, nil, 'x').size)
      end

      it 'heads each window after the first with when it ends' do
        lines = run_passes(first, first + second, record: false, pid: nil)
        shown = readings(lines)
        expect(shown.size).to eq(first.size + second.size)
        expect(lines.grep(/\A--/)).to eq(['-- 5-hour window ends at 12:55 --'])
        expect(lines.index('-- 5-hour window ends at 12:55 --')).to eq(lines.index(shown[first.size]) - 1)
      end

      it 'shows every reading that comes in after starting with none, once each' do
        lines = body(run_passes([], first.take(5), first + second, record: false, pid: nil))
        expect(readings(lines).size).to eq(first.size + second.size)
        expect(lines.first).to eq(readings(lines).first)
        expect(lines.first).to start_with('03:05 |')
        expect(lines.grep(/\A--/)).to eq(['-- 5-hour window ends at 12:55 --'])
        expect(readings(lines).last).to start_with('08:10 |')
      end
    end

    it "gives a reading with no active window no heading, though it's a different window" do
      records = window_records + [idle_record(NOW + 120, 3.0)]
      lines = run_passes(window_records, records, record: false, pid: nil)
      expect(lines.grep(/\A--/)).to be_empty
      expect(lines).to include('08:02 | no active 5-hour window (3% used)')
    end

    it 'passes --no-record and the running recorder to the warning' do
      expect(run_once(record: false, pid: nil).last).to eq('08:15 | no new readings for 15m.')
      expect(run_once(record: false, pid: 4321).last)
        .to eq('08:15 | no new readings for 15m. Check the output of the recorder (pid 4321)')
    end
  end

  describe '.header' do
    it 'names the rate window and the 7-day column' do
      expect(m.header(45)).to include('| Used |   7d | 45m Burn Rate')
    end
  end
end
