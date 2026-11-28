# frozen_string_literal: true

# Reading the token and the usage. The token specs never read the real home
# directory or keychain, and fetch_usage's stub the token and
# Net::HTTP.start, so no real request is sent.
RSpec.describe ClaudeLimitWatch::UsageApi do
  let(:m) { described_class }

  describe '.parse' do
    def window(util, resets)
      { 'utilization' => util, 'resets_at' => resets, 'limit_dollars' => nil, 'locked_reason' => nil }
    end

    # The response's shape, trimmed: other keys are ignored.
    def body(five_hour: window(46.0, '2026-11-25T18:30:00.327206+00:00'),
      seven_day: window(85.0, '2026-11-26T17:00:00.327227+00:00'))
      JSON.generate('five_hour' => five_hour, 'seven_day' => seven_day, 'seven_day_opus' => nil,
        'extra_usage' => { 'is_enabled' => false, 'utilization' => 0.0 })
    end

    it 'reads the 5-hour and 7-day windows' do
      expect(m.parse(body)).to eq(util: 46.0, resets: Time.utc(2026, 11, 25, 18, 30, 0.327206r),
        util_7d: 85.0, resets_7d: Time.utc(2026, 11, 26, 17, 0, 0.327227r))
    end

    it 'reads a window with no reset time (none active)' do
      expect(m.parse(body(five_hour: window(0.0, nil)))).to include(util: 0.0, resets: nil)
    end

    it 'leaves out the 7-day window when the response has none' do
      [nil, {}, window(nil, nil)].each do |seven_day|
        expect(m.parse(body(seven_day: seven_day))).to include(util_7d: nil, resets_7d: nil)
      end
    end

    it 'returns an error without a 5-hour window' do
      [nil, {}, window('46', nil)].each do |five_hour|
        expect(m.parse(body(five_hour: five_hour))).to eq('no 5-hour window in response')
      end
    end
  end

  describe '.macos?' do
    it 'reads the platform' do
      { 'arm64-darwin23' => true, 'x86_64-linux' => false }.each do |platform, macos|
        stub_const('RUBY_PLATFORM', platform)
        expect(m.macos?).to eq(macos)
      end
    end
  end

  describe '.access_token' do
    let(:credentials) { JSON.generate('claudeAiOauth' => { 'accessToken' => 'tok' }) }

    context 'when on Linux' do
      # Never the real home directory.
      let(:home) { Dir.mktmpdir('home', SPEC_TMP_DIR) }

      before do
        allow(m).to receive(:macos?).and_return(false)
        allow(Dir).to receive(:home).and_return(home)
      end

      def write_credentials(content)
        FileUtils.mkdir_p(File.join(home, '.claude'))
        File.write(File.join(home, '.claude', '.credentials.json'), content)
      end

      it "reads the token from Claude Code's credentials file" do
        write_credentials(credentials)
        expect(m.access_token).to eq('tok')
      end

      it 'has no token without the file' do
        expect(m.access_token).to be_nil
      end

      it 'has no token when the file is malformed or has none' do
        ['{', '{}', JSON.generate('claudeAiOauth' => {})].each do |content|
          write_credentials(content)
          expect(m.access_token).to be_nil
        end
      end
    end

    context 'when on macOS' do
      before { allow(m).to receive(:macos?).and_return(true) }

      def stub_keychain(out, success)
        allow(Open3).to receive(:capture2)
          .and_return([out, instance_double(Process::Status, success?: success)])
      end

      it 'reads the token from the keychain' do
        stub_keychain(credentials, true)
        expect(m.access_token).to eq('tok')
        expect(Open3).to have_received(:capture2)
          .with('security', 'find-generic-password', '-s', 'Claude Code-credentials', '-w')
      end

      it 'has no token when the keychain has none' do
        stub_keychain('', false)
        expect(m.access_token).to be_nil
      end
    end
  end

  describe '.fetch_usage' do
    let(:http) { instance_double(Net::HTTP) }
    let(:body) { JSON.generate('five_hour' => { 'utilization' => 46.0, 'resets_at' => nil }) }

    before do
      allow(m).to receive(:access_token).and_return('tok')
      allow(Net::HTTP).to receive(:start).and_yield(http)
    end

    # Fetches with the endpoint answering with a response of the class; returns
    # the result and the request sent.
    def fetch(response_class, code)
      res = response_class.new('1.1', code, 'message')
      allow(res).to receive(:body).and_return(body)
      sent = nil
      allow(http).to receive(:request) do |req|
        sent = req
        res
      end
      [m.fetch_usage, sent]
    end

    it 'sends the token only to api.anthropic.com, with timeouts' do
      result, req = fetch(Net::HTTPOK, '200')
      expect(result).to eq(util: 46.0, resets: nil, util_7d: nil, resets_7d: nil)
      expect(Net::HTTP).to have_received(:start)
        .with('api.anthropic.com', 443, use_ssl: true, open_timeout: 10, read_timeout: 10)
      expect(req.uri.to_s).to eq('https://api.anthropic.com/api/oauth/usage')
      expect(req['Authorization']).to eq('Bearer tok')
      expect(req['anthropic-beta']).to eq('oauth-2025-04-20')
      expect(req['Accept']).to eq('application/json')
    end

    it 'returns an error string for an unsuccessful response' do
      [
        [Net::HTTPUnauthorized, '401', 'token expired (refreshes when a Claude Code session next runs)'],
        [Net::HTTPTooManyRequests, '429',
          'rate-limited by the usage endpoint (HTTP 429); try a longer interval'],
        [Net::HTTPInternalServerError, '500', 'HTTP 500 from usage endpoint'],
      ].each do |response_class, code, error|
        expect(fetch(response_class, code).first).to eq(error)
      end
    end

    it 'returns a raised error as a string' do
      allow(Net::HTTP).to receive(:start).and_raise(SocketError, 'getaddrinfo failed')
      expect(m.fetch_usage).to eq('SocketError: getaddrinfo failed')
    end

    it 'returns an error without sending a request when there are no credentials' do
      allow(m).to receive(:access_token).and_return(nil)
      expect(m.fetch_usage).to eq('no Claude Code credentials found')
      expect(Net::HTTP).not_to have_received(:start)
    end
  end
end
