# frozen_string_literal: true

# Shared vectors of AGENTS.md "Internal-call authentication". No database needed: rspec spec/internal_auth_spec.rb
require 'rspec'
require 'stringio'
require_relative '../app/middleware/internal_auth'

KEY = '0123456789abcdef0123456789abcdef'
TOKEN = 'test-caller-token-0123456789abcdef'
TOKEN_HASH = '4e165f89851e66dc1038992da86c2a344ac9d83a3e1fabfc6129e59bc51246bc'
V1 = '59f9df27b122faa8ef77303b68b04808e1fcee05bc9b6aef4fd5b62cc330d2da'

RSpec.describe InternalAuth do
  def auth(mode = 'enforce', now = 1_700_000_000)
    InternalAuth.new(mode: mode, gateway_key: KEY, callers: "contract-api:#{TOKEN_HASH}",
                     public_routes: ['GET /public/**', '/open'], now: -> { now })
  end

  def h(hash)
    ->(n) { hash.find { |k, _| k.casecmp?(n) }&.last }
  end

  def signed(sig, id = '43')
    h('X-User-Type' => 'customer', 'X-User-Id' => id, 'X-Gateway-Ts' => '1700000000', 'X-Gateway-Auth' => sig)
  end

  it 'matches the shared vectors' do
    expect(InternalAuth.sign(KEY, 'GET', '/customers/43?x=1', 'customer', '43', '', 1_700_000_000)).to eq(V1)
    expect(InternalAuth.sign(KEY, 'POST', '/admin/sessions', 'user', '7', '3,6', 1_700_000_000))
      .to eq('cb00be15995a3652fa5d418c84f22a7f619b96250bca362e0d0a0768ba0486ba')
    expect(InternalAuth.sign(KEY, 'GET', '/health', nil, nil, nil, 1_700_000_000))
      .to eq('4684b04ee295e4de31112e4f41cc5a30e4fdc1c9902d83a3002ac2f062701318')
  end

  it 'accepts a valid signature and refuses tampered or expired ones' do
    expect(auth.identify('GET', '/customers/43?x=1', signed(V1)).first).to eq('gateway')
    expect(auth.identify('GET', '/customers/43?x=1', signed(V1, '44')).last).to eq('bad-gateway-signature')
    expect(auth.identify('GET', '/customers/44?x=1', signed(V1)).last).to eq('bad-gateway-signature')
    expect(auth('enforce', 1_700_000_061).identify('GET', '/customers/43?x=1', signed(V1)).last).to eq('expired-gateway-signature')
    expect(auth('enforce', 1_700_000_060).identify('GET', '/customers/43?x=1', signed(V1)).first).to eq('gateway')
  end

  it 'handles missing, unknown and revoked callers and public routes' do
    a = auth
    expect(a.identify('GET', '/x', h('X-User-Type' => 'customer'))).to eq(['anonymous', nil, 'no-credentials'])
    expect(a.identify('POST', '/x', h('X-Caller' => 'contract-api', 'X-Caller-Token' => TOKEN)).first).to eq('caller')
    expect(a.identify('POST', '/x', h('X-Caller' => 'pendulo', 'X-Caller-Token' => TOKEN)).last).to eq('unknown-caller')
    expect(a.identify('POST', '/x', h('X-Caller' => 'contract-api', 'X-Caller-Token' => 'no')).last).to eq('bad-caller-token')
    revoked = InternalAuth.new(mode: 'enforce', gateway_key: KEY, callers: '')
    expect(revoked.identify('POST', '/x', h('X-Caller' => 'contract-api', 'X-Caller-Token' => TOKEN)).last).to eq('unknown-caller')
    expect(a.public?('GET', '/public/x/y?z=1')).to be true
    expect(a.public?('POST', '/public/x')).to be false
    expect(a.public?('POST', '/open/')).to be true
    expect(a.public?('GET', '/open/more')).to be false
    expect(a.public?('GET', '/health')).to be true
  end

  describe InternalAuthMiddleware do
    def run(mw, path, headers = {}, ip = '172.18.0.9')
      seen = nil
      env = { 'REQUEST_METHOD' => 'GET', 'REQUEST_URI' => path, 'PATH_INFO' => path, 'REMOTE_ADDR' => ip }
      headers.each { |k, v| env["HTTP_#{k.upcase.tr('-', '_')}"] = v }
      status, = InternalAuthMiddleware.new(->(e) { seen = e; [200, {}, ['ok']] }, auth: mw[:auth], rate_limit: mw[:limit], log: StringIO.new).call(env)
      [status, seen]
    end

    forged = { 'X-User-Type' => 'user', 'X-User-Id' => '1' }

    it 'refuses in enforce, strips on public routes, serves in report' do
      status, seen = run({ auth: auth }, '/private', forged)
      expect(status).to eq(401)
      expect(seen).to be_nil
      status, seen = run({ auth: auth }, '/public/a', forged)
      expect(status).to eq(200)
      expect(seen['HTTP_X_USER_TYPE']).to be_nil
      _, seen = run({ auth: auth('report') }, '/private', forged)
      expect(seen['HTTP_X_USER_TYPE']).to eq('user')
      _, seen = run({ auth: auth }, '/x', 'X-Caller' => 'contract-api', 'X-Caller-Token' => TOKEN)
      expect(seen[InternalAuth::CALLER_ENV]).to eq('contract-api')
    end

    it 'rate-limits public routes per client address' do
      limit = PublicRateLimit.new(limit: 2, mode: 'enforce', now: -> { 1_700_000_000 })
      mw = { auth: auth, limit: limit }
      expect(run(mw, '/public/a').first).to eq(200)
      expect(run(mw, '/public/a').first).to eq(200)
      expect(run(mw, '/public/a').first).to eq(429)
      expect(run(mw, '/public/a', {}, '10.0.0.2').first).to eq(200)
      report = { auth: auth, limit: PublicRateLimit.new(limit: 0, mode: 'report') }
      expect(run(report, '/public/a').first).to eq(200)
    end
  end
end
