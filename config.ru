require_relative 'app/telemetry'
require_relative 'app'
require_relative 'app/middleware/internal_auth'

# Internal-call authentication (AGENTS.md): every route is public (catalogue of countries, states and cities), so it
# identifies callers and drops forged X-User-* headers; then a per-IP rate limit on the public routes
# (LOCALIZATION_RATE_LIMIT_PER_MIN, default 600 per minute, generous for Moses).
use InternalAuthMiddleware, auth: InternalAuth.from_env(['/**']), rate_limit: PublicRateLimit.from_env
run LocalizationApp
