# frozen_string_literal: true

require 'openssl'
require 'digest'
require 'json'

# Internal-call authentication (AGENTS.md "Internal-call authentication"; same rules in every service).
#
# gateway:   valid X-Gateway-Auth = hex HMAC-SHA256(GATEWAY_SIGNING_KEY, METHOD\nTARGET\nX-User-Type\nX-User-Id\n
#            X-User-Perms\nX-Gateway-Ts), at most 60 s old. Only then are the X-User-* headers the gateway's.
# caller:    X-Caller + X-Caller-Token whose SHA-256 (hex) is that name's entry in INTERNAL_CALLERS (name:sha256,...).
# anonymous: anything else; allowed only on the service's public routes.
# INTERNAL_AUTH_MODE: off | report (log "internal-auth would refuse ...", serve) | enforce (401).
class InternalAuth
  MAX_SKEW = 60
  CALLER_ENV = 'internal_auth.caller'

  attr_reader :mode, :callers

  def initialize(mode: nil, gateway_key: nil, callers: nil, public_routes: [], now: -> { Time.now.to_i })
    m = mode.to_s.strip.downcase
    @mode = %w[report enforce].include?(m) ? m : 'off'
    @key = gateway_key.to_s
    @callers = {}
    callers.to_s.split(',').each do |e|
      name, sep, hex = e.partition(':')
      hex = hex.strip.downcase
      @callers[name.strip.downcase] = [hex].pack('H*') if !sep.empty? && !name.strip.empty? && hex.match?(/\A[0-9a-f]{64}\z/)
    end
    @public = public_routes.map do |r|
      p = r.split
      p.size == 2 ? [p[0].upcase, p[1].downcase] : ['*', p[0].downcase]
    end
    @now = now
  end

  def self.from_env(public_routes = [])
    new(mode: ENV['INTERNAL_AUTH_MODE'], gateway_key: ENV['GATEWAY_SIGNING_KEY'], callers: ENV['INTERNAL_CALLERS'],
        public_routes: public_routes)
  end

  def gateway_key_configured?
    @key.bytesize >= 32
  end

  def self.sign(key, method, target, type, id, perms, ts)
    OpenSSL::HMAC.hexdigest('SHA256', key, [method.upcase, target, type.to_s, id.to_s, perms.to_s, ts.to_s].join("\n"))
  end

  def self.matches?(pattern, path)
    p = pattern.split('/', -1)
    s = path.split('/', -1)
    p.each_with_index do |seg, i|
      return true if seg == '**'
      return false if i >= s.size
      return false if seg != '*' && seg != s[i]
    end
    p.size == s.size
  end

  # [kind, caller, reason]; header is a lambda name -> value or nil
  def identify(method, target, header)
    reason = 'no-credentials'
    sig = header.call('X-Gateway-Auth').to_s.strip
    unless sig.empty?
      reason = check_gateway(method, target, header, sig)
      return ['gateway', 'gateway', nil] if reason.nil?
    end
    name = header.call('X-Caller').to_s.strip
    token = header.call('X-Caller-Token').to_s.strip
    unless name.empty? && token.empty?
      n = name.downcase
      want = @callers[n]
      return ['anonymous', n, 'unknown-caller'] if want.nil?
      return ['anonymous', n, 'bad-caller-token'] unless OpenSSL.fixed_length_secure_compare(want, Digest::SHA256.digest(token))

      return ['caller', n, nil]
    end
    ['anonymous', nil, reason]
  end

  def public?(method, target)
    path = target.split('?', 2).first.to_s.downcase
    path = path.chomp('/') if path.size > 1
    return true if ['/health', '/actuator/health'].include?(path)

    @public.any? { |m, p| (m == '*' || m == method.upcase) && self.class.matches?(p, path) }
  end

  private

  def check_gateway(method, target, header, sig)
    return 'gateway-key-not-configured' unless gateway_key_configured?

    raw = header.call('X-Gateway-Ts').to_s.strip
    return 'bad-gateway-ts' unless raw.match?(/\A-?\d+\z/)
    return 'expired-gateway-signature' if (@now.call - raw.to_i).abs > MAX_SKEW

    want = self.class.sign(@key, method, target, header.call('X-User-Type'), header.call('X-User-Id'),
                           header.call('X-User-Perms'), raw.to_i)
    want.bytesize == sig.bytesize && OpenSSL.fixed_length_secure_compare(want, sig.downcase) ? nil : 'bad-gateway-signature'
  end
end

# Rack middleware: internal-call authentication, then the per-IP rate limit of the public routes.
class InternalAuthMiddleware
  def initialize(app, auth:, rate_limit: nil, log: $stdout)
    @app = app
    @auth = auth
    @limit = rate_limit
    @log = log
    @log.puts "internal-auth mode=#{auth.mode} gatewayKey=#{auth.gateway_key_configured? ? 'set' : 'missing'} callers=#{auth.callers.size}"
    @log.flush if @log.respond_to?(:flush)
  end

  def call(env)
    # the rate limit needs the gateway signature to know the client address, so it is off with internal auth off
    return @app.call(env) if @auth.mode == 'off'

    method = env['REQUEST_METHOD']
    target = env['REQUEST_URI'].to_s
    target = env['PATH_INFO'].to_s + (env['QUERY_STRING'].to_s.empty? ? '' : "?#{env['QUERY_STRING']}") unless target.start_with?('/')
    path = target.split('?', 2).first
    header = ->(n) { env["HTTP_#{n.upcase.tr('-', '_')}"] }
    kind, caller, reason = @auth.identify(method, target, header)
    if kind == 'caller'
      env[InternalAuth::CALLER_ENV] = caller
      say "internal-auth caller=#{caller} #{method} #{path}"
      return @app.call(env)
    end
    env[InternalAuth::CALLER_ENV] = caller if kind == 'gateway'
    if @limit
      ip = client_ip(env, kind == 'gateway')
      limited = @limit.hit(ip)
      if limited
        if @limit.mode == 'enforce'
          say "rate-limit refused ip=#{ip} path=#{method} #{path}"
          return [429, { 'content-type' => 'application/json', 'retry-after' => @limit.window.to_s }, ['{"error":"rate_limited"}']]
        end
        say "rate-limit would refuse ip=#{ip} path=#{method} #{path}" if @limit.mode == 'report'
      end
    end
    return @app.call(env) if kind == 'gateway'

    open = @auth.public?(method, target)
    ip = env['REMOTE_ADDR'] || '?'
    who = caller ? "#{caller}@#{ip}" : ip
    if @auth.mode == 'report'
      say "internal-auth would refuse caller=#{who} path=#{method} #{path} reason=#{reason}" unless open
      return @app.call(env)
    end
    unless open
      say "internal-auth refused caller=#{who} path=#{method} #{path} reason=#{reason}"
      return [401, { 'content-type' => 'application/json' }, [JSON.generate(error: 'internal_auth', reason: reason)]]
    end
    env.keys.select { |k| k.start_with?('HTTP_X_USER_', 'HTTP_X_STAFF_') }.each { |k| env.delete(k) }
    @app.call(env)
  end

  private

  # Behind the gateway the socket address is the gateway's: the client is CF-Connecting-IP (set by Cloudflare),
  # else the first X-Forwarded-For entry. Those headers are trusted only on a gateway-signed request.
  def client_ip(env, via_gateway)
    if via_gateway
      cf = env['HTTP_CF_CONNECTING_IP'].to_s.strip
      return cf unless cf.empty?

      xff = env['HTTP_X_FORWARDED_FOR'].to_s.split(',').first.to_s.strip
      return xff unless xff.empty?
    end
    env['REMOTE_ADDR'] || '?'
  end

  def say(msg)
    @log.puts msg
    @log.flush if @log.respond_to?(:flush)
  end
end

# Fixed-window counter per IP, in memory (one Puma process). LOCALIZATION_RATE_LIMIT_PER_MIN (default 600, generous
# for Moses: a page reads a few lists), LOCALIZATION_RATE_LIMIT_MODE off | report | enforce (default: INTERNAL_AUTH_MODE).
class PublicRateLimit
  attr_reader :mode, :window

  def initialize(limit: 600, window: 60, mode: 'report', now: -> { Time.now.to_i })
    @limit = limit
    @window = window
    @mode = mode
    @now = now
    @hits = {}
    @lock = Mutex.new
  end

  def self.from_env
    mode = (ENV['LOCALIZATION_RATE_LIMIT_MODE'] || ENV['INTERNAL_AUTH_MODE'] || 'off').strip.downcase
    return nil unless %w[report enforce].include?(mode)

    new(limit: (ENV['LOCALIZATION_RATE_LIMIT_PER_MIN'] || '600').to_i, mode: mode)
  end

  # true when this request is over the limit
  def hit(ip)
    slot = @now.call / @window
    @lock.synchronize do
      @hits.delete_if { |_, (s, _)| s != slot } if @hits.size > 10_000
      s, n = @hits[ip]
      n = s == slot ? n + 1 : 1
      @hits[ip] = [slot, n]
      n > @limit
    end
  end
end
