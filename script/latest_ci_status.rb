# frozen_string_literal: true

# Shows the newest CI run for the current branch, run by `rake ci`. Adapted
# from cov-loupe's: it prints the run's title, status, and URL, then the
# failed jobs' logs if it failed, or how to watch it if it's still running.
# It only reads, through gh; it never starts, cancels, or reruns anything.

require 'json'
require 'open3'

class LatestCiStatus
  ROOT = File.expand_path('..', __dir__)
  # Only ci.yml: Dependabot's runs on the branch would otherwise show too.
  WORKFLOW = 'ci.yml'
  FAILED = %w[failure startup_failure timed_out].freeze

  class Failure < StandardError; end

  # Runs a command; returns [stdout, stderr, success?].
  RUNNER = ->(cmd) do
    stdout, stderr, status = Open3.capture3(*cmd)
    [stdout, stderr, status.success?]
  end

  # Runs a command with its output going straight to the terminal.
  STREAMER = ->(cmd) { system(*cmd) }

  def initialize(out: $stdout, err: $stderr, runner: RUNNER, streamer: STREAMER)
    @out = out
    @err = err
    @runner = runner
    @streamer = streamer
  end

  # Returns true when it could show the status (whatever the status is);
  # prints the reason and returns false otherwise.
  def call
    Dir.chdir(ROOT) { show_status }
    true
  rescue Errno::ENOENT => e # A command not found, for example gh.
    @err.puts "✗ #{e.message}. Is it installed and on PATH?"
    false
  rescue Failure => e
    @err.puts "✗ #{e.message}"
    false
  end

  private def show_status
    branch = current_branch
    @out.puts "Fetching the latest #{WORKFLOW} run for branch #{branch}..."
    runs = latest_runs(branch)
    if runs.empty?
      @out.puts "No #{WORKFLOW} runs found for branch '#{branch}'."
    else
      show_run(runs.first)
    end
  end

  private def current_branch
    stdout, stderr, success = @runner.call(%w[git rev-parse --abbrev-ref HEAD])
    fail!("Couldn't get the current branch:\n#{stderr}") unless success

    branch = stdout.strip
    fail!('Not on a branch (detached HEAD); check out one first.') if branch == 'HEAD'

    branch
  end

  private def latest_runs(branch)
    stdout, stderr, success = @runner.call(['gh', 'run', 'list', '--workflow', WORKFLOW, '--branch', branch,
      '--limit', '1', '--json', 'databaseId,status,conclusion,url,displayTitle,createdAt'])
    fail!("Couldn't list the runs. Is gh installed and authenticated?\n#{stderr}") unless success

    runs = JSON.parse(stdout)
    fail!("gh's run list isn't a list: #{stdout.strip[0, 200]}") unless runs.is_a?(Array) && runs.all?(Hash)
    runs
  rescue JSON::ParserError => e
    fail!("Couldn't read gh's run list: #{e.message}")
  end

  private def fail!(message)
    raise Failure, message
  end

  private def show_run(run)
    id, status, conclusion = run.values_at('databaseId', 'status', 'conclusion')
    shown = status == 'completed' ? (conclusion || 'unknown') : status.to_s
    @out.puts
    @out.puts 'Latest Run Details:'
    @out.puts '-------------------'
    @out.puts "Title:      #{run['displayTitle']}"
    @out.puts "ID:         #{id}"
    @out.puts "Time:       #{run['createdAt']}"
    @out.puts "Status:     #{colorize(shown.upcase, status_color(status, conclusion))}"
    @out.puts "URL:        #{run['url']}"
    show_next(status, conclusion, id)
  end

  private def show_next(status, conclusion, id)
    if status == 'completed' && FAILED.include?(conclusion)
      @out.puts
      @out.puts colorize('Fetching failure logs...', 31)
      @out.puts '------------------------'
      @out.flush
      @streamer.call(['gh', 'run', 'view', id.to_s, '--log-failed'])
    elsif status == 'in_progress'
      @out.puts
      @out.puts colorize('Build is currently running... ⏳', 34)
      @out.puts "You can watch it with: gh run watch #{id}"
    elsif status == 'queued'
      @out.puts
      @out.puts colorize('Build is queued... 🕒', 34)
    end
  end

  # ANSI colors only on a terminal, so piped output stays plain.
  private def colorize(text, color_code)
    @out.tty? ? "\e[#{color_code}m#{text}\e[0m" : text
  end

  private def status_color(status, conclusion)
    return 34 unless status == 'completed' # Blue: in progress or queued.

    case conclusion
    when 'success' then 32 # Green
    when *FAILED then 31 # Red
    when 'cancelled' then 33 # Yellow
    else 37 # White
    end
  end
end
