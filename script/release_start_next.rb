# frozen_string_literal: true

require 'pathname'

# Starts development on the next version after a release: bumps VERSION to the
# next patch prerelease (e.g. 0.2.0 -> 0.2.1.pre) so local builds are distinct
# from the released gem, and inserts a '## X.Y.Z (unreleased)' heading above
# the current version's heading in RELEASE_NOTES.md. Run via
# `bundle exec rake release:start_next`.
class ReleaseStartNext
  ROOT = Pathname.new(File.expand_path('..', __dir__))
  VERSION_FILE = 'lib/claude_limit_watch/version.rb'
  NOTES_FILE = 'RELEASE_NOTES.md'

  VERSION_LINE_RE = /^([ \t]*VERSION[ \t]*=[ \t]*)(['"])([^'"]+)\2([ \t]*(?:#[^\r\n]*)?\r?)$/.freeze
  VALID_VERSION_RE = /\A\d+\.\d+\.\d+(?:\.[0-9A-Za-z]+)*\z/.freeze
  UNRELEASED_HEADING_RE = /^## [^\r\n]*\bunreleased\b[^\r\n]*\r?$/i.freeze
  RELEASED_HEADING_RE = /^## (\d+\.\d+\.\d+(?:\.[0-9A-Za-z]+)*) \(\d{4}-\d{2}-\d{2}\)[ \t]*\r?$/.freeze
  FENCE_OPEN_RE = /\A[ \t]{0,3}(`{3,}|~{3,})([^\r\n]*)/.freeze

  class Failure < StandardError; end

  def initialize(root: ROOT, out: $stdout, err: $stderr)
    @root = Pathname.new(root)
    @out = out
    @err = err
  end

  def call
    version_source = read(VERSION_FILE)
    notes = read(NOTES_FILE)
    masked_notes = mask_code_and_comments(notes)

    current = verify_ready!(version_source, masked_notes)
    next_release = next_patch_version(current)
    next_version = "#{next_release}.pre"

    heading_index = masked_notes.index(release_heading_pattern(current))
    newline = line_ending_at(notes, heading_index)
    updated_notes = notes.dup.insert(heading_index, "## #{next_release} (unreleased)#{newline * 2}")

    write_updates(version_source, next_version, notes, updated_notes)

    @out.puts "Updated #{VERSION_FILE} to #{next_version} and added " \
              "'## #{next_release} (unreleased)' to #{NOTES_FILE}."
    print_next_steps(next_version)
    true
  rescue Failure, IOError, SystemCallError => e
    @err.puts e.message
    false
  end

  # Best-effort rollback of written files on failure so a rerun works cleanly;
  # warns if a restore itself fails so the user knows to restore from git.
  private def write_updates(version_source, next_version, original_notes, updated_notes)
    written = [[VERSION_FILE, version_source]]
    write(VERSION_FILE, replace_version(version_source, next_version))
    written << [NOTES_FILE, original_notes]
    write(NOTES_FILE, updated_notes)
  rescue
    written.reverse_each { |path, content| restore_quietly(path, content) }
    raise
  end

  private def restore_quietly(path, content)
    current = begin
      @root.join(path).binread.force_encoding(Encoding::UTF_8)
    rescue SystemCallError
      nil
    end
    return if current == content

    write(path, content)
  rescue => e
    @err.puts "WARNING: Failed to restore #{path}: #{e.message}. Restore it from git."
  end

  private def verify_ready!(version_source, masked_notes)
    current = version_from(version_source)
    unless current && valid_version?(current)
      fail!("#{VERSION_FILE} does not have exactly one valid VERSION assignment")
    end

    parsed = Gem::Version.new(current)
    fail!("Current VERSION #{current} is already a prerelease.") if parsed.prerelease?
    unless parsed.segments.size == 3
      fail!("Current VERSION #{current} must have exactly three segments (MAJOR.MINOR.PATCH).")
    end

    verify_release_notes!(masked_notes, current, parsed)
    current
  end

  private def verify_release_notes!(masked_notes, current, parsed)
    matches = masked_notes.scan(release_heading_pattern(current))
    if matches.empty?
      fail!("#{NOTES_FILE} has no finalized heading for #{current}. " \
            'Release it before starting the next version.')
    end
    fail!("#{NOTES_FILE} has multiple finalized headings for #{current}.") if matches.size > 1

    released = released_versions(masked_notes)
    latest = released.max
    unless latest == parsed
      fail!("Current VERSION #{current} is not the latest release in #{NOTES_FILE} (#{latest}).")
    end
    unless released.first == parsed
      fail!("Current VERSION #{current} is not the first dated release in #{NOTES_FILE} (#{released.first}).")
    end
    if masked_notes.match?(UNRELEASED_HEADING_RE)
      fail!("#{NOTES_FILE} already has an '(unreleased)' heading.")
    end
  end

  private def fail!(message)
    raise Failure, message
  end

  private def version_from(source)
    matches = source.scan(VERSION_LINE_RE)
    matches.size == 1 ? matches.first[2] : nil
  end

  private def valid_version?(version)
    Gem::Version.correct?(version) && VALID_VERSION_RE.match?(version)
  end

  private def replace_version(source, new_version)
    source.sub(VERSION_LINE_RE, "\\1\\2#{new_version}\\2\\4")
  end

  private def release_heading_pattern(version)
    /^## #{Regexp.escape(version)} \(\d{4}-\d{2}-\d{2}\)[ \t]*\r?$/
  end

  # Single-pass state machine replacing non-newline characters inside standard
  # fenced code blocks (closing fence >= opening length) and HTML comments
  # (including unterminated ones) with spaces so character offsets match notes.
  # Intentionally lightweight: does not parse inline code spans or HTML blocks.
  private def mask_code_and_comments(notes)
    fence_char = nil
    fence_len = 0
    in_comment = false

    notes.lines.map do |line|
      if fence_char
        if line.match?(/\A[ \t]{0,3}#{Regexp.escape(fence_char)}{#{fence_len},}[ \t]*\r?\n?\z/)
          fence_char = nil
          fence_len = 0
        end
        mask_non_newlines(line)
      elsif !in_comment && (fence = fence_open(line))
        fence_char, fence_len = fence
        mask_non_newlines(line)
      else
        masked_line, in_comment = mask_comments_in_line(line, in_comment)
        masked_line
      end
    end.join
  end

  private def mask_comments_in_line(line, in_comment)
    pos = 0
    masked = +''

    while pos < line.length
      if in_comment
        close_index = line.index('-->', pos)
        if close_index
          end_pos = close_index + 3
          masked << mask_non_newlines(line[pos...end_pos])
          pos = end_pos
          in_comment = false
        else
          masked << mask_non_newlines(line[pos..])
          break
        end
      else
        open_index = line.index('<!--', pos)
        if open_index
          masked << line[pos...open_index] << '    '
          pos = open_index + 4
          in_comment = true
        else
          masked << line[pos..]
          break
        end
      end
    end

    [masked, in_comment]
  end

  private def fence_open(line)
    match = FENCE_OPEN_RE.match(line)
    return nil unless match

    marker = match[1]
    return nil if marker[0] == '`' && match[2].include?('`')

    [marker[0], marker.length]
  end

  private def mask_non_newlines(text)
    text.gsub(/[^\r\n]/, ' ')
  end

  private def line_ending_at(text, index)
    newline_index = text.index("\n", index)
    if newline_index
      newline_index > 0 && text[newline_index - 1] == "\r" ? "\r\n" : "\n"
    else
      text.include?("\r\n") ? "\r\n" : "\n"
    end
  end

  private def released_versions(masked_notes)
    masked_notes
      .scan(RELEASED_HEADING_RE)
      .map { |match| Gem::Version.new(match.first) }
  end

  private def print_next_steps(next_version)
    @out.puts <<~TEXT

      Next steps (see docs/dev/RELEASING.md):
        git --no-pager diff
        git add #{VERSION_FILE} #{NOTES_FILE}
        git commit -m 'Start development on #{next_version}'
        git push origin main
    TEXT
  end

  private def next_patch_version(version)
    major, minor, patch = Gem::Version.new(version).segments
    "#{major}.#{minor}.#{patch + 1}"
  end

  # Binary, so that line endings are kept on every platform.
  private def read(path)
    content = @root.join(path).binread.force_encoding(Encoding::UTF_8)
    fail!("#{path} is not valid UTF-8.") unless content.valid_encoding?
    content
  rescue SystemCallError => e
    fail!("Couldn't read #{path}: #{e.message}")
  end

  private def write(path, content)
    @root.join(path).binwrite(content)
  end
end
