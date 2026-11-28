# frozen_string_literal: true

# Finding, starting and stopping the recorder. Process.spawn and Process.kill
# are stubbed: no real recorder is started or signalled.
RSpec.describe ClaudeLimitWatch::Recorder do
  let(:m) { described_class }

  before { FileUtils.rm_f(ClaudeLimitWatch::History.lock_file) }

  it 'finds no recorder without a lock file' do
    expect(m.pid).to be_nil
  end

  it 'finds no recorder when nothing holds the lock' do
    File.write(ClaudeLimitWatch::History.lock_file, '99999')
    expect(m.pid).to be_nil
  end

  it 'finds the recorder holding the lock' do
    File.open(ClaudeLimitWatch::History.lock_file, File::RDWR | File::CREAT) do |lock|
      lock.write('4321')
      lock.flush
      # flock locks are per open file, so a second open (as pid does) sees it.
      lock.flock(File::LOCK_EX)
      expect(m.pid).to eq(4321)
    end
  end

  describe 'a held lock without a pid' do
    def hold_lock
      File.open(ClaudeLimitWatch::History.lock_file, File::RDWR | File::CREAT) do |lock|
        lock.flock(File::LOCK_EX)
        yield lock
      end
    end

    it 'has no pid, without waiting' do
      hold_lock do
        expect(m).not_to receive(:sleep)
        expect(m.pid).to be_nil
      end
    end

    it "is something else's if no pid comes, so stop signals nothing and says so" do
      hold_lock do
        allow(m).to receive(:sleep)
        expect(m.find).to eq([nil, true])
        expect(Process).not_to receive(:kill)
        expect do
          expect { m.stop }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
        end.to output(/\ASomething holds .* but isn't a recorder; not stopping anything/).to_stderr
        expect(m.status)
          .to eq([nil, "Something holds #{ClaudeLimitWatch::History.lock_file} but isn't a recorder."])
      end
    end

    it "is a starting recorder's if its pid comes, which stop then stops" do
      hold_lock do |lock|
        allow(m).to receive(:sleep) do
          lock.write('4321')
          lock.flush
        end
        expect(m.find).to eq([4321, false])
      end
    end
  end

  describe '.find' do
    it 'finds no recorder without a held lock, without waiting' do
      expect(m).not_to receive(:sleep)
      expect(m.find).to eq([nil, false])
    end

    it 'finds none, and starts one, if the lock is let go during the wait' do
      allow(m).to receive(:lock_held?).and_return(true, false)
      allow(m).to receive(:sleep)
      expect(m.find).to eq([nil, false])
      allow(m).to receive_messages(pid: nil, start: 999)
      expect(m.ensure_running.first).to eq(999)
      expect(m).to have_received(:start).once
    end
  end

  it "doesn't return the pid of a recorder that exited while it was read" do
    File.write(ClaudeLimitWatch::History.lock_file, '4321')
    # Held at the first check, then free.
    allow(m).to receive(:held?).and_return(true, false)
    expect(m.pid).to be_nil
  end

  it 'finds a recorder that starts while the viewer starts one too' do
    allow(Process).to receive_messages(spawn: 999, detach: nil)
    allow(m).to receive(:sleep)
    allow(m).to receive(:pid).and_return(nil, nil, 4321) # the other recorder writes its pid
    expect(m.start).to eq(4321)
  end

  describe '.run' do
    before do
      allow(m).to receive(:trap)
      allow(ClaudeLimitWatch::History).to receive(:prune)
      allow(m).to receive(:record_once)
      allow(m).to receive(:sleep).and_raise(StopIteration) # ends the loop
    end

    after { FileUtils.rm_f(ClaudeLimitWatch::History.lock_file) } # its lock, still held

    it 'says how to stop it when it starts recording' do
      expect { m.run(5) }.to output(/\ARecording .* Stop with Ctrl-C or: claude-limit-watch stop\n/).to_stdout
    end

    it 'says in UTC when it starts recording with --utc' do
      ClaudeLimitWatch::Format.utc = true
      expect { m.run(5) }.to output(/\(pid \d+\)\. Times are in UTC\. Stop with Ctrl-C/).to_stdout
    end

    it 'exits, without recording, when another recorder holds the lock' do
      File.open(ClaudeLimitWatch::History.lock_file, File::RDWR | File::CREAT) do |lock|
        lock.write('4321')
        lock.flush
        lock.flock(File::LOCK_EX) # run's own open of the file can't lock it
        expect do
          expect { m.run(5) }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
        end.to output(/\AAnother recorder is already running \(pid 4321\)\. Only one can run/).to_stderr
      end
      expect(m).not_to have_received(:trap)
      expect(m).not_to have_received(:record_once)
    end
  end

  describe '.record_once' do
    before do
      allow(Time).to receive(:now).and_return(NOW + 15)
      allow(ClaudeLimitWatch::UsageApi).to receive(:fetch_usage)
        .and_return(util: 46.0, resets: NOW + 3600, util_7d: 85.0, resets_7d: NOW + 86_400)
    end

    it 'prints the reading in local time' do
      in_zone('Asia/Singapore') do
        expect { m.record_once(5) }.to output("16:00:15   46%  window ends 17:00  7d  85%\n").to_stdout
      end
    end

    it 'prints it in UTC with --utc' do
      ClaudeLimitWatch::Format.utc = true
      in_zone('Asia/Singapore') do
        expect { m.record_once(5) }.to output("08:00:15   46%  window ends 09:00  7d  85%\n").to_stdout
      end
    end

    it 'records the 7-day usage, and reads it back' do
      expect { m.record_once(5) }.to output.to_stdout
      expect(ClaudeLimitWatch::History.read.last)
        .to include(util: 46.0, resets: NOW + 3600, util_7d: 85.0, resets_7d: NOW + 86_400)
    end

    it 'leaves out the 7-day usage when the response has none' do
      allow(ClaudeLimitWatch::UsageApi).to receive(:fetch_usage)
        .and_return(util: 46.0, resets: NOW + 3600, util_7d: nil, resets_7d: nil)
      expect { m.record_once(5) }.to output("08:00:15   46%  window ends 09:00\n").to_stdout
      expect(File.readlines(ClaudeLimitWatch::History.file).last).not_to include('7d')
      expect(ClaudeLimitWatch::History.read.last).not_to have_key(:util_7d)
    end

    it 'prints and records an error' do
      allow(ClaudeLimitWatch::UsageApi).to receive(:fetch_usage).and_return('HTTP 500 from usage endpoint')
      expect { m.record_once(5) }.to output("08:00:15  error: HTTP 500 from usage endpoint\n").to_stdout
      expect(ClaudeLimitWatch::History.read.last)
        .to eq(t: NOW + 15, interval: 5.0, error: 'HTTP 500 from usage endpoint')
    end
  end

  it 'says so when asked to stop with no recorder running' do
    expect { m.stop }.to output("No recorder is running.\n").to_stdout
  end

  describe '.stop of a running recorder' do
    before do
      allow(m).to receive(:find).and_return([4321, false])
      allow(m).to receive(:sleep)
    end

    def expect_failure(message)
      expect do
        expect { m.stop }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
      end.to output(message).to_stderr
    end

    it 'stops it' do
      allow(m).to receive(:pid).and_return(4321, nil)
      expect(Process).to receive(:kill).with('TERM', 4321)
      expect { m.stop }.to output("Stopped the recorder (pid 4321).\n").to_stdout
    end

    it 'says so when it had already exited' do
      allow(Process).to receive(:kill).and_raise(Errno::ESRCH)
      expect { m.stop }.to output("The recorder (pid 4321) had already exited.\n").to_stdout
    end

    it "exits when it isn't allowed to stop it" do
      allow(Process).to receive(:kill).and_raise(Errno::EPERM)
      expect_failure("Not allowed to stop pid 4321.\n")
    end

    it 'exits when it keeps running' do
      allow(m).to receive(:pid).and_return(4321)
      allow(Process).to receive(:kill)
      expect_failure("Sent TERM to pid 4321, but it's still running.\n")
      expect(m).to have_received(:sleep).exactly(50).times
    end
  end

  describe '.start' do
    let(:command) { ['nohup', RbConfig.ruby, ClaudeLimitWatch::EXECUTABLE, 'record', '--file'] }

    # Starts the recorder, in the background, and returns what it was spawned
    # with: the command, then the options hash.
    def spawn_args
      args = nil
      allow(Process).to receive(:spawn) do |*a|
        args = a
        999
      end
      expect(Process).to receive(:detach).with(999)
      allow(m).to receive(:sleep)
      allow(m).to receive(:pid).and_return(nil, 999)
      expect(m.start).to eq(999)
      expect(Process).to have_received(:spawn).once
      args
    end

    it 'starts the recorder in the background, on this history file' do
      history = ClaudeLimitWatch::History
      expect(spawn_args).to eq([*command, history.file,
        { in: File::NULL, out: [history.log_file, 'a'], err: %i[child out], pgroup: true }])
    end

    it 'starts the recorder with --utc when the viewer has it' do
      ClaudeLimitWatch::Format.utc = true
      expect(spawn_args[0...-1]).to eq([*command, SPEC_HISTORY_FILE, '--utc'])
    end

    it 'starts the recorder on a history file given with --file' do
      allow(ClaudeLimitWatch::History).to receive(:file).and_return('/custom/h.jsonl')
      allow(FileUtils).to receive(:mkdir_p)
      expect(spawn_args[0...-1]).to eq([*command, '/custom/h.jsonl'])
    end
  end

  describe '.status' do
    it 'names a running recorder' do
      allow(m).to receive(:find).and_return([4321, false])
      expect(m.status)
        .to eq([4321, 'Recorder running in the background (pid 4321). Stop it with: claude-limit-watch stop'])
    end

    it 'says when none is' do
      expect(m.status).to eq([nil, 'No recorder is running.'])
    end
  end

  describe '.stop_command' do
    it 'is the stop command for the default history file' do
      expect(m.stop_command(4321)).to eq('claude-limit-watch stop')
    end

    it 'gives stop the history file, for another file' do
      allow(ClaudeLimitWatch::History).to receive(:default_file).and_return('/elsewhere/history.jsonl')
      file = Shellwords.escape(SPEC_HISTORY_FILE)
      expect(m.stop_command(4321)).to eq("claude-limit-watch stop --file #{file}")
      expect(m.stop_hint(4321)).to end_with("Stop it with: claude-limit-watch stop --file #{file}")
    end

    it 'quotes the history file for the shell' do
      allow(ClaudeLimitWatch::History)
        .to receive_messages(file: '/my dir/h.jsonl', default_file: '/elsewhere/h.jsonl')
      expect(m.stop_command(4321)).to eq('claude-limit-watch stop --file /my\\ dir/h.jsonl')
    end

    it 'is kill when brief (the panel footer), for another file' do
      allow(ClaudeLimitWatch::History).to receive(:default_file).and_return('/elsewhere/history.jsonl')
      expect(m.stop_command(4321, brief: true)).to eq('kill 4321')
      expect(m.stop_command(4321)).not_to include('kill')
    end

    it 'is the stop command for the default file, even when brief' do
      expect(m.stop_command(4321, brief: true)).to eq('claude-limit-watch stop')
    end

    it "gives --file when XDG_STATE_HOME can't be expanded, which a bare stop couldn't use" do
      allow(ClaudeLimitWatch::History).to receive(:default_file).and_return('~nosuchuser/state/h.jsonl')
      file = Shellwords.escape(SPEC_HISTORY_FILE)
      expect(m.stop_command(4321)).to eq("claude-limit-watch stop --file #{file}")
    end
  end

  describe '.stale_hint' do
    it 'says to check a running recorder' do
      [true, false].each do |record|
        expect(m.stale_hint(4321, record: record)).to eq('Check the output of the recorder (pid 4321)')
      end
    end

    it 'says to restart a viewer that starts the recorder' do
      expect(m.stale_hint(nil, record: true)).to eq('Restart the viewer, or see recorder.log')
    end

    it "has nothing to say to a viewer that doesn't" do
      expect(m.stale_hint(nil, record: false)).to be_nil
    end
  end

  it 'reports a recorder that is already running' do
    allow(m).to receive_messages(lock_held?: true, pid: 4321)
    expect(m).not_to receive(:start)
    expect(m.ensure_running).to eq(
      [4321, 'Recorder running in the background (pid 4321). Stop it with: claude-limit-watch stop']
    )
  end

  it 'waits for a recorder that has the lock but no pid yet, rather than starting another' do
    allow(m).to receive(:lock_held?).and_return(true)
    allow(m).to receive(:pid).and_return(nil, nil, 4321)
    allow(m).to receive(:sleep)
    expect(m).not_to receive(:start)
    expect(m.ensure_running.first).to eq(4321)
  end

  it "doesn't start a recorder when something else holds the lock" do
    allow(m).to receive_messages(lock_held?: true, pid: nil)
    allow(m).to receive(:sleep)
    expect(m).not_to receive(:start)
    expect(m.ensure_running)
      .to eq([nil, "Something holds #{ClaudeLimitWatch::History.lock_file} " \
                   "but isn't a recorder; not starting one"])
  end

  it 'tells whether something holds the lock' do
    expect(m.lock_held?).to be(false) # no lock file
    File.write(ClaudeLimitWatch::History.lock_file, '')
    expect(m.lock_held?).to be(false)
    File.open(ClaudeLimitWatch::History.lock_file) do |lock|
      lock.flock(File::LOCK_EX)
      expect(m.lock_held?).to be(true)
    end
  end

  it 'reports a recorder it started' do
    allow(m).to receive_messages(pid: nil, start: 999)
    expect(m.ensure_running).to eq(
      [999, 'Started the recorder (every 5m). ' \
            'Recorder running in the background (pid 999). Stop it with: claude-limit-watch stop']
    )
  end

  it "reports a recorder that doesn't come up" do
    allow(Process).to receive_messages(spawn: 999, detach: nil)
    allow(m).to receive(:sleep)
    allow(m).to receive(:pid).and_return(nil)
    expect(m.ensure_running)
      .to eq([nil, "Couldn't start the recorder; see #{ClaudeLimitWatch::History.log_file}"])
  end
end
