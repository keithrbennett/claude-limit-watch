# frozen_string_literal: true

require_relative '../script/latest_ci_status'

RSpec.describe LatestCiStatus do
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:branch) { 'main' }
  let(:run) do
    {
      'databaseId' => 123, 'status' => 'completed', 'conclusion' => 'success',
      'url' => 'https://github.com/example/repo/actions/runs/123', 'displayTitle' => 'A change',
      'createdAt' => '2026-11-29T10:00:00Z'
    }
  end
  let(:runs_json) { JSON.generate([run]) }
  # Commands that fail, by their start, with their stderr.
  let(:failures) { {} }
  let(:commands) { [] }
  let(:streamed) { [] }
  let(:runner) do
    ->(cmd) do
      command = cmd.join(' ')
      commands << command
      failure = failures.find { |prefix, _| command.start_with?(prefix) }
      next ['', failure.last, false] if failure
      next ["#{branch}\n", '', true] if command.start_with?('git rev-parse')

      [runs_json, '', true]
    end
  end
  let(:streamer) { ->(cmd) { streamed << cmd.join(' ') } }

  def check
    described_class.new(out: out, err: err, runner: runner, streamer: streamer).call
  end

  it 'lists only the newest ci.yml run for the current branch' do
    check
    expect(commands.last).to eq('gh run list --workflow ci.yml --branch main --limit 1 ' \
                                '--json databaseId,status,conclusion,url,displayTitle,createdAt')
  end

  it "shows the run's details, without colors when not on a terminal" do
    expect(check).to be(true)
    expect(out.string).to include('Fetching the latest ci.yml run for branch main...')
    [
      /Title:\s+A change$/, /ID:\s+123$/, /Time:\s+2026-11-29T10:00:00Z$/, /Status:\s+SUCCESS$/,
      %r{URL:\s+https://github\.com/example/repo/actions/runs/123$}
    ].each do |line|
      expect(out.string).to match(line)
    end
    expect(out.string).not_to include("\e[")
    expect(streamed).to be_empty
  end

  [
    ['success', 32], ['failure', 31], ['startup_failure', 31], ['timed_out', 31],
    ['cancelled', 33], ['skipped', 37]
  ].each do |conclusion, color|
    it "colors a completed run that ended in #{conclusion} on a terminal" do
      run['conclusion'] = conclusion
      allow(out).to receive(:tty?).and_return(true)
      check
      expect(out.string).to include("Status:     \e[#{color}m#{conclusion.upcase}\e[0m")
    end
  end

  it 'shows a completed run with no conclusion as UNKNOWN' do
    run['conclusion'] = nil
    check
    expect(out.string).to match(/Status:\s+UNKNOWN$/)
  end

  %w[failure startup_failure timed_out].each do |conclusion|
    it "shows the failed jobs' logs for a run that ended in #{conclusion}" do
      run['conclusion'] = conclusion
      expect(check).to be(true)
      expect(out.string).to include('Fetching failure logs...')
      expect(streamed).to eq(['gh run view 123 --log-failed'])
    end
  end

  [
    ['in_progress', ['Build is currently running... ⏳', 'You can watch it with: gh run watch 123']],
    ['queued', ['Build is queued... 🕒']],
  ].each do |status, messages|
    it "says when the run is #{status}" do
      run.merge!('status' => status, 'conclusion' => nil)
      check
      expect(out.string).to match(/Status:\s+#{status.upcase}$/)
      messages.each { |message| expect(out.string).to include(message) }
      expect(streamed).to be_empty
    end
  end

  it 'says when the branch has no runs' do
    runs_json.replace('[]')
    expect(check).to be(true)
    expect(out.string).to include("No ci.yml runs found for branch 'main'.")
  end

  [
    [{ 'git rev-parse' => 'not a repo' }, nil, "Couldn't get the current branch:\nnot a repo"],
    [
      { 'gh run list' => 'auth needed' }, nil,
      "Couldn't list the runs. Is gh installed and authenticated?\nauth needed"
    ],
    [{}, 'not json', "Couldn't read gh's run list:"],
    [{}, '{"a": 1}', %(gh's run list isn't a list: {"a": 1})],
  ].each do |failing, json, message|
    it "fails with: #{message.lines.first.strip}" do
      failures.merge!(failing)
      runs_json.replace(json) if json
      expect(check).to be(false)
      expect(err.string).to include("✗ #{message}")
    end
  end

  context 'when on a detached HEAD' do
    let(:branch) { 'HEAD' }

    it 'fails without listing runs' do
      expect(check).to be(false)
      expect(err.string).to include('✗ Not on a branch (detached HEAD); check out one first.')
      expect(commands).to eq(['git rev-parse --abbrev-ref HEAD'])
    end
  end

  it 'fails when a command is missing' do
    runner = ->(_cmd) { raise Errno::ENOENT, 'gh' }
    expect(described_class.new(out: out, err: err, runner: runner).call).to be(false)
    expect(err.string).to include('✗ No such file or directory - gh. Is it installed and on PATH?')
  end
end
