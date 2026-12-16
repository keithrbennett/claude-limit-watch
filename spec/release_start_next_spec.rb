# frozen_string_literal: true

require 'stringio'
require 'tmpdir'
require_relative '../script/release_start_next'

RSpec.describe ReleaseStartNext do
  let(:root) { Pathname.new(Dir.mktmpdir) }
  let(:version_file) { root.join('lib/claude_limit_watch/version.rb') }
  let(:notes_file) { root.join('RELEASE_NOTES.md') }
  let(:files) { [version_file, notes_file] }
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }

  before do
    version_file.dirname.mkpath
    version_file.write(
      "module ClaudeLimitWatch\n  VERSION = '0.2.0'\n  HOMEPAGE = 'https://example.com'\nend\n"
    )
    notes_file.write("# Release Notes\n\n## 0.2.0 (2026-11-29)\n\n- Café\n")
  end

  after { root.rmtree }

  def start_next
    out.truncate(0)
    out.rewind
    err.truncate(0)
    err.rewind
    result = described_class.new(root: root, out: out, err: err).call
    [result, out.string, err.string]
  end

  def rejected_start_next
    before = files.map(&:binread)
    result, _out, err_text = start_next
    expect(result).to be(false)
    expect(files.map(&:binread)).to eq(before)
    err_text
  end

  it 'bumps VERSION to the next patch prerelease and inserts an unreleased heading' do
    result, out_text, err_text = start_next

    expect(result).to be(true)
    expect(version_file.read).to eq(
      "module ClaudeLimitWatch\n  VERSION = '0.2.1.pre'\n  HOMEPAGE = 'https://example.com'\nend\n"
    )
    expect(notes_file.read(encoding: 'UTF-8')).to eq(
      "# Release Notes\n\n## 0.2.1 (unreleased)\n\n## 0.2.0 (2026-11-29)\n\n- Café\n"
    )
    expect(out_text).to include(
      '0.2.1.pre',
      'git add lib/claude_limit_watch/version.rb RELEASE_NOTES.md',
      "git commit -m 'Start development on 0.2.1.pre'"
    )
    expect(out_text).not_to include('git add -u')
    expect(err_text).to be_empty
  end

  it 'preserves CRLF line endings' do
    files.each { |file| file.binwrite(file.binread.gsub("\n", "\r\n")) }
    result, _out, err_text = start_next

    expect(result).to be(true)
    expect(err_text).to be_empty
    expect(notes_file.binread).to include("## 0.2.1 (unreleased)\r\n\r\n## 0.2.0 (2026-11-29)\r\n")
    expect(files.map(&:binread)).to all(satisfy { |text| text.count("\n") == text.scan("\r\n").size })
  end

  it 'ignores a release heading inside a comment' do
    comment = "<!--\n## 0.2.0 (2026-01-01)\n-->\n"
    notes_file.write(comment + notes_file.read)
    start_next

    expect(notes_file.read(encoding: 'UTF-8'))
      .to start_with("#{comment}# Release Notes\n\n## 0.2.1 (unreleased)\n\n## 0.2.0 (2026-11-29)")
  end

  it 'ignores a lone code fence inside an HTML comment' do
    comment = "<!--\n```\n-->\n"
    notes_file.write("# Release Notes\n\n#{comment}## 0.2.0 (2026-11-29)\n\n- Café\n")
    result, _out, err_text = start_next

    expect(result).to be(true)
    expect(err_text).to be_empty
    expect(notes_file.read(encoding: 'UTF-8')).to eq(
      "# Release Notes\n\n#{comment}## 0.2.1 (unreleased)\n\n## 0.2.0 (2026-11-29)\n\n- Café\n"
    )
  end

  it 'does not let fences inside HTML comments hide a real unreleased heading' do
    notes_file.write(
      "# Release Notes\n\n<!--\n```\n-->\n## 0.3.0 (unreleased)\n<!--\n```\n-->\n## 0.2.0 (2026-11-29)\n"
    )
    expect(rejected_start_next).to include("already has an '(unreleased)' heading")
  end

  it 'ignores an HTML comment opener inside a fenced code block' do
    fence = "```html\n<!--\n```\n\n"
    notes_file.write("# Release Notes\n\n#{fence}## 0.2.0 (2026-11-29)\n\n- Café\n")
    result, _out, err_text = start_next

    expect(result).to be(true)
    expect(err_text).to be_empty
    expect(notes_file.read(encoding: 'UTF-8')).to eq(
      "# Release Notes\n\n#{fence}## 0.2.1 (unreleased)\n\n## 0.2.0 (2026-11-29)\n\n- Café\n"
    )
  end

  it 'masks headings inside an unterminated HTML comment' do
    notes_file.write("# Release Notes\n\n<!--\n## 0.2.0 (2026-11-29)\n")
    expect(rejected_start_next).to include('has no finalized heading for 0.2.0')
  end

  it 'uses the heading line ending when a file has mixed line endings' do
    notes_file.binwrite("# Release Notes\r\n\n## 0.2.0 (2026-11-29)\n\n- Café\n")
    result, _out, err_text = start_next

    expect(result).to be(true)
    expect(err_text).to be_empty
    expect(notes_file.binread).to include("## 0.2.1 (unreleased)\n\n## 0.2.0 (2026-11-29)\n")
  end

  it 'preserves CRLF when the current heading is the last line without a trailing newline' do
    notes_file.binwrite("# Release Notes\r\n\r\n## 0.2.0 (2026-11-29)")
    result, _out, err_text = start_next

    expect(result).to be(true)
    expect(err_text).to be_empty
    expect(notes_file.binread).to eq(
      "# Release Notes\r\n\r\n## 0.2.1 (unreleased)\r\n\r\n## 0.2.0 (2026-11-29)"
    )
  end

  it 'preserves a trailing comment on the VERSION line' do
    version_file.write("module ClaudeLimitWatch\n  VERSION = '0.2.0' # current\nend\n")
    result, _out, err_text = start_next

    expect(result).to be(true)
    expect(err_text).to be_empty
    expect(version_file.read).to eq("module ClaudeLimitWatch\n  VERSION = '0.2.1.pre' # current\nend\n")
  end

  it 'ignores headings inside fenced code blocks' do
    fence = "```markdown\n## 0.9.0 (2026-12-31)\n## 0.9.1 (unreleased)\n```\n\n"
    notes_file.write("# Release Notes\n\n#{fence}## 0.2.0 (2026-11-29)\n\n- Café\n")
    result, _out, err_text = start_next

    expect(result).to be(true)
    expect(err_text).to be_empty
    expect(notes_file.read(encoding: 'UTF-8')).to eq(
      "# Release Notes\n\n#{fence}## 0.2.1 (unreleased)\n\n## 0.2.0 (2026-11-29)\n\n- Café\n"
    )
  end

  [
    ['backticks', '```', '````'],
    ['tildes', '~~~', '~~~~'],
  ].each do |kind, open_fence, close_fence|
    it "closes a #{kind} code fence when the closing fence is longer than the opening fence" do
      fence = "#{open_fence}markdown\n## 0.9.0 (2026-12-31)\n#{close_fence}\n\n"
      notes_file.write("# Release Notes\n\n#{fence}## 0.2.0 (2026-11-29)\n\n- Café\n")
      result, _out, err_text = start_next

      expect(result).to be(true)
      expect(err_text).to be_empty
      expect(notes_file.read(encoding: 'UTF-8')).to eq(
        "# Release Notes\n\n#{fence}## 0.2.1 (unreleased)\n\n## 0.2.0 (2026-11-29)\n\n- Café\n"
      )
    end
  end

  it 'rejects a prerelease VERSION' do
    version_file.write("VERSION = '0.2.1.pre'\n")
    expect(rejected_start_next).to include('already a prerelease')
  end

  it 'rejects an unreadable VERSION' do
    version_file.write("VERSION = '0.2'\n")
    expect(rejected_start_next).to include('does not have exactly one valid VERSION')
  end

  it 'rejects mismatched quotes in VERSION' do
    version_file.write("VERSION = '0.2.0\"\n")
    expect(rejected_start_next).to include('does not have exactly one valid VERSION')
  end

  it 'rejects multiple VERSION assignments' do
    version_file.write("VERSION = '0.2.0'\nVERSION = '0.2.0'\n")
    expect(rejected_start_next).to include('does not have exactly one valid VERSION')
  end

  it 'rejects a missing input file cleanly' do
    notes_file.delete
    result, _out, err_text = start_next
    expect(result).to be(false)
    expect(err_text).to include("Couldn't read RELEASE_NOTES.md")
  end

  it 'rejects invalid UTF-8 in input files cleanly' do
    notes_file.binwrite("# Release Notes\n\n## 0.2.0 (2026-11-29)\n\n- \xFF\n")
    expect(rejected_start_next).to include('RELEASE_NOTES.md is not valid UTF-8.')
  end

  it 'rejects when the current version has no finalized heading in RELEASE_NOTES.md' do
    notes_file.write("# Release Notes\n\n## 0.2.0 (unreleased)\n\n- New\n")
    expect(rejected_start_next).to include('has no finalized heading for 0.2.0')
  end

  it 'rejects duplicated finalized headings for the current version' do
    notes_file.write("# Release Notes\n\n## 0.2.0 (2026-11-29)\n\n## 0.2.0 (2026-11-28)\n")
    expect(rejected_start_next).to include('has multiple finalized headings for 0.2.0')
  end

  ['## 0.3.0 (unreleased)', '## 0.3.0 (Unreleased)', '## Unreleased'].each do |heading|
    it "rejects when RELEASE_NOTES.md already has '#{heading}'" do
      notes_file.write("# Release Notes\n\n#{heading}\n\n## 0.2.0 (2026-11-29)\n\n- Café\n")
      expect(rejected_start_next).to include("already has an '(unreleased)' heading")
    end
  end

  it 'rejects when VERSION is not the latest release in RELEASE_NOTES.md' do
    notes_file.write("# Release Notes\n\n## 0.3.0 (2026-12-17)\n\n- Newer\n\n" \
                     "## 0.2.0 (2026-11-29)\n\n- Café\n")
    expect(rejected_start_next).to include('is not the latest release in RELEASE_NOTES.md (0.3.0)')
  end

  it 'rejects when an older dated release appears above the current version' do
    notes_file.write("# Release Notes\n\n## 0.1.0 (2026-11-23)\n\n- Older\n\n" \
                     "## 0.2.0 (2026-11-29)\n\n- Café\n")
    expect(rejected_start_next).to include('is not the first dated release in RELEASE_NOTES.md (0.1.0)')
  end

  it 'rejects a version without exactly three segments' do
    version_file.write("VERSION = '0.2.0.1'\n")
    notes_file.write("# Release Notes\n\n## 0.2.0.1 (2026-11-29)\n\n- Café\n")
    expect(rejected_start_next).to include('must have exactly three segments')
  end

  it 'inserts above the current version heading even if an older heading appears earlier' do
    notes_file.write("# Release Notes\n\n## 0.1.0\n\n- Older\n\n## 0.2.0 (2026-11-29)\n\n- Café\n")
    start_next
    expect(notes_file.read(encoding: 'UTF-8')).to eq(
      "# Release Notes\n\n## 0.1.0\n\n- Older\n\n" \
      "## 0.2.1 (unreleased)\n\n## 0.2.0 (2026-11-29)\n\n- Café\n"
    )
  end

  %w[lib/claude_limit_watch/version.rb RELEASE_NOTES.md].each do |path|
    it "restores both files and can be run again after a partial write failure on #{path}" do
      failing = described_class.new(root: root, out: out, err: err)
      failed_once = false
      allow(failing).to receive(:write).and_call_original
      allow(failing).to receive(:write).with(path, anything) do |target, content|
        unless failed_once
          failed_once = true
          root.join(target).binwrite(content[0, 5])
          raise Errno::ENOSPC
        end
        root.join(target).binwrite(content)
      end
      expect(failing.call).to be(false)
      expect(err.string).not_to be_empty

      result, _out, _err = start_next
      expect(result).to be(true)
      expect(version_file.read).to include('0.2.1.pre')
      expect(notes_file.read).to include('## 0.2.1 (unreleased)')
    end
  end

  it 'does not rewrite RELEASE_NOTES.md or warn on restore if writing VERSION fails before modifying it' do
    failing = described_class.new(root: root, out: out, err: err)
    allow(failing).to receive(:write).and_call_original
    allow(failing).to receive(:write).with('lib/claude_limit_watch/version.rb', /0\.2\.1\.pre/)
      .and_raise(Errno::EACCES)
    expect(failing).not_to receive(:write).with('RELEASE_NOTES.md', anything)
    expect(failing.call).to be(false)
    expect(err.string).not_to include('WARNING: Failed to restore')
  end

  it 'warns and returns false if rollback also fails after a file was modified' do
    failing = described_class.new(root: root, out: out, err: err)
    allow(failing).to receive(:write).and_call_original
    allow(failing).to receive(:write).with('RELEASE_NOTES.md', anything).and_raise(Errno::ENOSPC)
    allow(failing).to receive(:write).with('lib/claude_limit_watch/version.rb', /0\.2\.0/)
      .and_raise(Errno::EACCES)
    expect(failing.call).to be(false)
    expect(err.string).to include('WARNING: Failed to restore lib/claude_limit_watch/version.rb')
  end

  it 'returns false cleanly on IOError during write after rolling back' do
    failing = described_class.new(root: root, out: out, err: err)
    allow(failing).to receive(:write).and_call_original
    allow(failing).to receive(:write).with('RELEASE_NOTES.md', anything).and_raise(IOError, 'closed stream')
    expect(failing.call).to be(false)
    expect(err.string).to include('closed stream')
    expect(version_file.read).to include("VERSION = '0.2.0'")
  end

  it 'wires release:start_next in the Rakefile' do
    require 'rake'
    app = Rake::Application.new
    saved_app = Rake.application
    begin
      Rake.application = app
      load File.expand_path('../Rakefile', __dir__)
      task = app['release:start_next']
      runner = instance_double(described_class, call: true)
      allow(described_class).to receive(:new).and_return(runner)
      task.invoke
      expect(runner).to have_received(:call)
    ensure
      Rake.application = saved_app
    end
  end
end
