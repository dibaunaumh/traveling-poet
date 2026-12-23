import Config

# Load .env file if it exists (dev convenience; prod uses Fly secrets)
if File.exists?(".env") do
  for line <- File.stream!(".env") do
    line = String.trim(line)

    unless String.starts_with?(line, "#") or line == "" do
      case String.split(line, "=", parts: 2) do
        [key, value] -> System.put_env(key, value)
        _ -> :ok
      end
    end
  end
end

if System.get_env("GOOGLE_CLIENT_ID") do
  config :ueberauth, Ueberauth.Strategy.Google.OAuth,
    client_id: System.get_env("GOOGLE_CLIENT_ID"),
    client_secret: System.get_env("GOOGLE_CLIENT_SECRET")
end

config :traveling_poet,
  phoenix_url: System.get_env("PHOENIX_URL", "http://localhost:4000"),
  sprites_api_url: System.get_env("SPRITES_API_URL", "https://api.sprites.dev/v1"),
  sprites_token: System.get_env("SPRITES_TOKEN"),
  sprite_namespace: System.get_env("SPRITE_NAMESPACE"),
  openclaw_stable_version: System.get_env("OPENCLAW_STABLE_VERSION", "2026.10.4"),
  # nil in test: .env loads in every env, and a live key would let tests hit
  # the real OpenRouter API (text or image) and spend money
  openrouter_api_key:
    if(config_env() == :test, do: nil, else: System.get_env("OPENROUTER_API_KEY")),
  # Pinned in test for the same reason the keys above are: runtime.exs loads
  # .env in every env, so whatever the fleet happens to run today would
  # otherwise decide what the model-policy tests assert. Two distinct values so
  # "scout beats fleet default" is a real assertion rather than a tautology.
  openrouter_model:
    if(config_env() == :test,
      do: "test/fleet-model",
      else: System.get_env("OPENROUTER_MODEL", "anthropic/claude-sonnet-4.6")
    ),
  scout_model:
    if(config_env() == :test,
      do: "test/scout-model",
      # Unset, scouts run on the fleet model: they are priced like wanderers
      # (dec-013), so they must not fall back to a dearer one.
      else:
        System.get_env("SCOUT_MODEL") ||
          System.get_env("OPENROUTER_MODEL", "anthropic/claude-sonnet-4.6")
    ),
  # Every poet's web_search (Provisioner.openclaw_config). Pinned in test like
  # the slugs above. Reaches the fleet only through Provisioner.upgrade_fleet/1.
  search_model:
    if(config_env() == :test,
      do: "test/search-model",
      else: System.get_env("SEARCH_MODEL", "perplexity/sonar")
    ),
  # image generation rides the OpenRouter key (Illustrations module);
  # IMAGE_GEN_API_KEY no longer exists
  image_gen_model: System.get_env("IMAGE_GEN_MODEL", "google/gemini-2.5-flash-image"),
  # Spot drawings go to their own model: the 2026-09-18 blind eval judged 7 of
  # 8 of this one's spots publishable against 1 of 8 of the main model's.
  # Pinned in test, like every other slug, so policy tests assert something.
  spot_image_model:
    if(config_env() == :test,
      do: "test/spot-image-model",
      else: System.get_env("SPOT_IMAGE_MODEL", "microsoft/mai-image-2.6-flash")
    ),
  # Narration (card-122): the entry read aloud through OpenRouter's speech
  # endpoint on the same key, read on demand when someone presses the ring
  # (dec-004). Unset model = feature off. Pinned in test so the module is
  # exercised against the Req.Test stub.
  narration_model:
    if(config_env() == :test,
      do: "test/narration-model",
      else: System.get_env("NARRATION_MODEL")
    ),
  narration_voice:
    if(config_env() == :test, do: "test-voice", else: System.get_env("NARRATION_VOICE")),
  # Hebrew pages (card-101, dec-009): Grok Voice "leo" in prod; unset falls
  # back to the voice above, which reads Hebrew with an English accent
  narration_model_he:
    if(config_env() == :test,
      do: "test/narration-model-he",
      else: System.get_env("NARRATION_MODEL_HE")
    ),
  narration_voice_he:
    if(config_env() == :test, do: "test-voice-he", else: System.get_env("NARRATION_VOICE_HE")),
  # Used only by the eval Mix tasks (Evals.ImageJudge). Pinned in test like
  # the slugs above.
  eval_judge_model:
    if(config_env() == :test,
      do: "test/judge-model",
      else: System.get_env("EVAL_JUDGE_MODEL", "anthropic/claude-sonnet-4.6")
    ),
  # Search eval only (mix tpoet.eval_search); the fleet has no Tavily key.
  # nil in test so no suite run can spend Tavily credits.
  tavily_api_key: if(config_env() == :test, do: nil, else: System.get_env("TAVILY_API_KEY")),
  # The places backfill (Guide.Extractor) and the topic classifier
  # (Guide.PlaceClassifier). Pinned in test for the same reason the model
  # slugs above are: .env loads in every env, so whatever the fleet happens
  # to run today must not decide what the tests assert. The default was
  # google/gemini-2.5-flash until OpenRouter retired it (404, 2026-12):
  # 3.5-flash-lite is the same price per token.
  extraction_model:
    if(config_env() == :test,
      do: "test/extraction-model",
      else: System.get_env("EXTRACTION_MODEL", "google/gemini-3.5-flash-lite")
    ),
  # Sort new places into the topic tree as poets send them (Guide.TopicTagging).
  # On wherever there is an OpenRouter key; off in test, where tests call the
  # tagging directly against a Req.Test stub.
  classify_places:
    config_env() != :test and System.get_env("OPENROUTER_API_KEY") not in [nil, ""] and
      System.get_env("CLASSIFY_PLACES", "true") == "true",
  # nil in test: runtime.exs loads .env in every env, and a real token here
  # would boot the Telegram Poller/Notifier inside the test run — they'd hit
  # the DB outside the sandbox and lock-jam SQLite (learned the hard way)
  telegram_bot_token:
    if(config_env() == :test, do: nil, else: System.get_env("TELEGRAM_BOT_TOKEN")),
  telegram_bot_username: System.get_env("TELEGRAM_BOT_USERNAME"),
  # Web Push (installed PWA / desktop notifications). Pinned in test so the
  # UI can be exercised whatever .env holds; the Notifier itself is switched
  # off in test (below) so a publish in the suite never leaves the sandbox.
  vapid_public_key:
    if(config_env() == :test,
      do:
        "BMLBb4sHn_gvlf8Tjjb3s67P6sEpq3lmwcNxGaM_ybj797EP8LK1omJUwB7an81116-exLbP_cNFqq0DuFwfPgg",
      else: System.get_env("VAPID_PUBLIC_KEY")
    ),
  vapid_private_key:
    if(config_env() == :test,
      do: "xqbjScFfhUpMTyfRYyABdl90i2cCwBTii1E7Cz2XHWY",
      else: System.get_env("VAPID_PRIVATE_KEY")
    ),
  # Contact the push services may use about our traffic; a URL is valid too.
  vapid_subject: System.get_env("VAPID_SUBJECT"),
  # Daily page email via Resend (Email, Email.Notifier). Nil in test: requests
  # go to the Req.Test stub, and the notifier stays off.
  resend_api_key: if(config_env() == :test, do: nil, else: System.get_env("RESEND_API_KEY")),
  email_from: System.get_env("EMAIL_FROM", "Traveling Poet <journal@poet.travel>"),
  # Hotel search on where-to-stay pages (Hotels, card-92) via LiteAPI. Nil in
  # test: requests go to the Req.Test stub. LITEAPI_BOOKING_URL is the
  # white-label booking site's hotel URL template; no Book link until set.
  liteapi_key: if(config_env() == :test, do: nil, else: System.get_env("LITEAPI_KEY")),
  # nil in test like the key: a local .env template leaked into hotels_test
  liteapi_booking_url:
    if(config_env() == :test, do: nil, else: System.get_env("LITEAPI_BOOKING_URL")),
  liteapi_currency: System.get_env("LITEAPI_CURRENCY", "EUR"),
  # "Save to Google Maps" (GooglePlaces, dec-012): place ids from Places API
  # (New), ids only. Nil in test: tests that need one set it, and requests go
  # to the Req.Test stub.
  google_maps_api_key:
    if(config_env() == :test, do: nil, else: System.get_env("GOOGLE_MAPS_API_KEY")),
  web_push_notifier: config_env() != :test,
  # "Near you" (card-71): the weekly near-home turn after a published page.
  # Off in test, where a run would start a poet turn nobody asked for; tests
  # that want it call NearHome directly or set this.
  near_home_enabled: config_env() != :test,
  # A drawing for every place on a route (Guide.PlaceDrawings): the poet turn
  # after a published page and on a guide visit. Off in test, like Near you.
  place_drawings_enabled: config_env() != :test,
  # Sign in with Apple (the iOS app), and later APNs and the App Store, all
  # signed with the one .p8 key from the developer account. nil in test, so a
  # real key in .env can never sign a request to Apple from the suite; tests
  # that need a key generate their own. The PEM may arrive with literal "\n"
  # (a Fly secret set on one line).
  apple_team_id: if(config_env() == :test, do: nil, else: System.get_env("APPLE_TEAM_ID")),
  apple_key_id: if(config_env() == :test, do: nil, else: System.get_env("APPLE_KEY_ID")),
  apple_private_key:
    if(config_env() == :test,
      do: nil,
      else:
        System.get_env("APPLE_PRIVATE_KEY") &&
          String.replace(System.get_env("APPLE_PRIVATE_KEY"), "\\n", "\n")
    ),
  # App Store review's sign-in into the demo account (ReviewLogin). Both must
  # be set for it to exist; nil in test, where the suite sets its own.
  review_login_email:
    if(config_env() == :test, do: nil, else: System.get_env("REVIEW_LOGIN_EMAIL")),
  review_login_password_hash:
    if(config_env() == :test, do: nil, else: System.get_env("REVIEW_LOGIN_PASSWORD_HASH")),
  # Xcode's local StoreKit testing signs purchases with a certificate that
  # chains to nothing; never accepted outside dev (see Payments.AppleIAP).
  apple_iap_allow_xcode:
    config_env() == :dev and System.get_env("APPLE_IAP_ALLOW_XCODE") == "true",
  apple_bundle_id:
    if(config_env() == :test,
      do: nil,
      else: System.get_env("APPLE_BUNDLE_ID") || "travel.poet.app"
    ),
  tigris_bucket_name: System.get_env("TIGRIS_BUCKET_NAME"),
  journey_check_interval_minutes:
    if(config_env() == :test,
      do: 0,
      else: String.to_integer(System.get_env("JOURNEY_CHECK_INTERVAL_MINUTES") || "0")
    ),
  # Missed-day watchdog: same test-env reasoning as the journey scheduler
  fleet_health_check_interval_minutes:
    if(config_env() == :test,
      do: 0,
      else: String.to_integer(System.get_env("FLEET_HEALTH_CHECK_INTERVAL_MINUTES") || "0")
    ),
  alert_telegram_chat_id: System.get_env("ALERT_TELEGRAM_CHAT_ID"),
  # Google Calendar trips: how often connected calendars are read (0 in
  # test: the suite calls Trips.CalendarSync.sync_user/1 directly), how far
  # ahead, and who may connect one: "admins" while Google verifies the
  # calendar scope, then "all"; "off" hides the card.
  calendar_sync_interval_minutes:
    if(config_env() == :test,
      do: 0,
      else: String.to_integer(System.get_env("CALENDAR_SYNC_INTERVAL_MINUTES") || "0")
    ),
  calendar_lookahead_days: String.to_integer(System.get_env("CALENDAR_LOOKAHEAD_DAYS") || "120"),
  calendar_enabled:
    if(config_env() == :test, do: "all", else: System.get_env("CALENDAR_ENABLED") || "admins"),
  # Quiz days (card-140): "all", "admins" (the first weeks) or "off". Off in
  # test so a suite's long journeys stay ordinary days; quiz tests turn it on.
  quiz_enabled:
    if(config_env() == :test, do: "off", else: System.get_env("QUIZ_ENABLED") || "admins"),
  # Whether a new reader's poet starts in the app loop with no sprite built
  # (card-155): "off" (every new poet gets a sprite, as before), "admins" or
  # "all". Off in test; the tests that need it turn it on.
  app_loop_new_poets:
    if(config_env() == :test,
      do: "off",
      else: System.get_env("APP_LOOP_NEW_POETS") || "off"
    ),
  # what counts as away from home, as one city, and as a trip rather than a move
  trip_away_km: String.to_integer(System.get_env("TRIP_AWAY_KM") || "150"),
  trip_same_city_km: String.to_integer(System.get_env("TRIP_SAME_CITY_KM") || "50"),
  trip_max_days: String.to_integer(System.get_env("TRIP_MAX_DAYS") || "45"),
  # First-entry retries. On by default (5m): unlike the schedulers above this
  # one is the difference between a new poet publishing and sitting silent
  # until tomorrow, so it should not need a secret set to work.
  first_entry_check_interval_minutes:
    if(config_env() == :test,
      do: 0,
      else: String.to_integer(System.get_env("FIRST_ENTRY_CHECK_INTERVAL_MINUTES") || "5")
    ),
  # Feedback markers: the poet is told about marked passages once the reader
  # has been quiet for MARKER_QUIET_MINUTES. 0 in test: the suite drives
  # Markers.Delivery.due/1 and claim/2 directly.
  marker_delivery_interval_minutes:
    if(config_env() == :test,
      do: 0,
      else: String.to_integer(System.get_env("MARKER_DELIVERY_INTERVAL_MINUTES") || "5")
    ),
  marker_quiet_minutes: String.to_integer(System.get_env("MARKER_QUIET_MINUTES") || "15"),
  # Revision turns are not credit-billed, so this cap is the only brake
  daily_marker_revisions_cap:
    String.to_integer(System.get_env("DAILY_MARKER_REVISIONS_CAP") || "4"),
  # Change stream (webhook mirror for external operator agents). Poll 0 in
  # test: the suite drives Capture.tick/1 and Delivery.deliver_pending/1
  # directly, and a live Worker would race the sandbox.
  change_stream_poll_seconds:
    if(config_env() == :test,
      do: 0,
      else: String.to_integer(System.get_env("CHANGE_STREAM_POLL_SECONDS") || "30")
    ),
  change_stream_batch_size:
    String.to_integer(System.get_env("CHANGE_STREAM_BATCH_SIZE") || "100"),
  change_stream_max_batch_wait_seconds:
    String.to_integer(System.get_env("CHANGE_STREAM_MAX_BATCH_WAIT_SECONDS") || "60"),
  change_stream_failure_threshold:
    String.to_integer(System.get_env("CHANGE_STREAM_FAILURE_THRESHOLD") || "5"),
  daily_runs_cap: String.to_integer(System.get_env("DAILY_RUNS_CAP") || "1"),
  daily_chat_turns_cap: String.to_integer(System.get_env("DAILY_CHAT_TURNS_CAP") || "50"),
  daily_image_cap: String.to_integer(System.get_env("DAILY_IMAGE_CAP") || "6"),
  # drawings of guide places, counted apart from the page's own drawings
  daily_place_drawings_cap: String.to_integer(System.get_env("DAILY_PLACE_DRAWINGS_CAP") || "8"),
  # the publish, plus a revision or two
  daily_narration_cap: String.to_integer(System.get_env("DAILY_NARRATION_CAP") || "10"),
  # false in test: Nominatim needs no API key, so unlike every other service
  # here there is nothing to nil out. Without this switch the suite would make
  # live OSM requests -- slow, flaky, and a good way to get the app's
  # User-Agent banned, which would break onboarding for real users.
  geocoding_enabled: config_env() != :test,
  # OSM policy is 1 req/s for the whole app. The Limiter enforces it.
  geocode_min_interval_ms: String.to_integer(System.get_env("GEOCODE_MIN_INTERVAL_MS") || "1100"),
  # How long a "never heard of it" answer stays cached before we ask again.
  geocode_miss_ttl_days: String.to_integer(System.get_env("GEOCODE_MISS_TTL_DAYS") || "30"),
  # Credits: whole credits per daily run by mission; welcome grant; alert
  # threshold in days of runway
  credit_rates: %{
    "wander" => String.to_integer(System.get_env("CREDIT_RATE_WANDER") || "1"),
    "scout" => String.to_integer(System.get_env("CREDIT_RATE_SCOUT") || "1")
  },
  signup_credits: String.to_integer(System.get_env("SIGNUP_CREDITS") || "10"),
  # Referral credits each side gets (dec-015; TravelingPoet.Referrals)
  referral_credits: String.to_integer(System.get_env("REFERRAL_CREDITS") || "10"),
  # A composed book edition: base + per chapter (stay), capped. Pinned in
  # test so the pricing tests assert these numbers, not whatever .env holds.
  book_compose_credits:
    if(config_env() == :test,
      do: %{base: 2, per_chapter: 1, max: 5},
      else: %{
        base: String.to_integer(System.get_env("BOOK_COMPOSE_CREDITS_BASE") || "2"),
        per_chapter: String.to_integer(System.get_env("BOOK_COMPOSE_CREDITS_PER_CHAPTER") || "1"),
        max: String.to_integer(System.get_env("BOOK_COMPOSE_CREDITS_MAX") || "10")
      }
    ),
  # PDFs render on the poet's sprite. "admins" until proven in production,
  # then "all"; "off" hides it.
  book_pdf_enabled:
    if(config_env() == :test, do: "all", else: System.get_env("BOOK_PDF_ENABLED") || "admins"),
  daily_book_pdf_cap: String.to_integer(System.get_env("DAILY_BOOK_PDF_CAP") || "4"),
  # One app-owned sprite that prints every PDF (Books.Pdf.RenderSprite), so
  # a poet without a sprite keeps its PDF; unset, each poet's own sprite.
  book_render_sprite:
    if(config_env() == :test, do: nil, else: System.get_env("BOOK_RENDER_SPRITE")),
  daily_book_compose_cap:
    if(config_env() == :test,
      do: 2,
      else: String.to_integer(System.get_env("DAILY_BOOK_COMPOSE_CAP") || "2")
    ),
  low_credits_days: String.to_integer(System.get_env("LOW_CREDITS_DAYS") || "3"),
  # nil in test so a live key in .env can never reach Stripe from the suite
  stripe_secret_key:
    if(config_env() == :test, do: nil, else: System.get_env("STRIPE_SECRET_KEY")),
  stripe_webhook_secret:
    if(config_env() == :test, do: nil, else: System.get_env("STRIPE_WEBHOOK_SECRET"))

# Real Stripe checkout only when both secrets are present; otherwise the
# clearly-labelled mock pay page (dev/test).
stripe_configured? =
  config_env() != :test and
    System.get_env("STRIPE_SECRET_KEY") not in [nil, ""] and
    System.get_env("STRIPE_WEBHOOK_SECRET") not in [nil, ""]

config :traveling_poet,
       :payments_provider,
       if(stripe_configured?,
         do: TravelingPoet.Payments.Stripe,
         else: TravelingPoet.Payments.Mock
       )

# Tigris (S3-compatible) — same env names alice-in / Fly's Tigris extension use
if System.get_env("AWS_ACCESS_KEY_ID") do
  config :ex_aws,
    access_key_id: System.get_env("AWS_ACCESS_KEY_ID"),
    secret_access_key: System.get_env("AWS_SECRET_ACCESS_KEY"),
    s3: [
      scheme: "https://",
      host:
        System.get_env("AWS_ENDPOINT_URL_S3", "fly.storage.tigris.dev")
        |> String.replace(~r{^https?://}, ""),
      region: System.get_env("AWS_REGION", "auto")
    ]
end

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/traveling_poet start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :traveling_poet, TravelingPoetWeb.Endpoint, server: true
end

config :traveling_poet, TravelingPoetWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

if config_env() == :prod do
  database_path =
    System.get_env("DATABASE_PATH") ||
      raise """
      environment variable DATABASE_PATH is missing.
      For example: /etc/traveling_poet/traveling_poet.db
      """

  config :traveling_poet, TravelingPoet.Repo,
    database: database_path,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "5")

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :traveling_poet, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  # The app answers on both the custom domain (PHX_HOST) and the Fly-provided
  # hostname; allow LiveView websockets from both so the fly.dev URL keeps
  # working as a fallback after the domain switch.
  extra_origins =
    case System.get_env("FLY_APP_NAME") do
      nil -> []
      app -> ["https://#{app}.fly.dev"]
    end

  config :traveling_poet, TravelingPoetWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    check_origin: ["https://#{host}" | extra_origins],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :traveling_poet, TravelingPoetWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :traveling_poet, TravelingPoetWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end

# Alice-in-Context tap (no-op unless AIC_ENDPOINT and AIC_TOKEN are set; the
# test env never posts: the suite checks the outbox through Req.Test)
config :alice_in_context,
  endpoint: if(config_env() == :test, do: nil, else: System.get_env("AIC_ENDPOINT")),
  token: System.get_env("AIC_TOKEN"),
  secret: System.get_env("AIC_SECRET"),
  source: "traveling-poet"

# Grafana (docs/observability/grafana.md). Each part is idle until its
# variables are set, and the test env never ships anything.
#   traces:     OTEL_EXPORTER_OTLP_ENDPOINT (+ OTEL_EXPORTER_OTLP_HEADERS),
#               read by the exporter itself
#   metrics:    METRICS_TOKEN guards GET /metrics for Grafana's scrape
#   dashboards: GRAFANA_URL + GRAFANA_TOKEN (a service account token)
#   logs:       LOKI_URL (+ LOKI_USER, LOKI_TOKEN)
otlp? = config_env() != :test and System.get_env("OTEL_EXPORTER_OTLP_ENDPOINT") not in [nil, ""]

config :opentelemetry,
  traces_exporter: if(otlp?, do: :otlp, else: :none),
  resource: [
    service: [name: System.get_env("OTEL_SERVICE_NAME", "traveling-poet")],
    deployment: [environment: System.get_env("DEPLOY_ENV", to_string(config_env()))]
  ]

config :traveling_poet,
  otel_tracing: otlp?,
  metrics_token: if(config_env() == :test, do: nil, else: System.get_env("METRICS_TOKEN")),
  grafana_prometheus_uid: System.get_env("GRAFANA_PROMETHEUS_UID", "grafanacloud-prom"),
  loki: [
    url: if(config_env() == :test, do: nil, else: System.get_env("LOKI_URL")),
    user: System.get_env("LOKI_USER"),
    token: System.get_env("LOKI_TOKEN"),
    env: System.get_env("DEPLOY_ENV", to_string(config_env())),
    app_log_level: String.to_atom(System.get_env("LOKI_APP_LOG_LEVEL", "warning"))
  ]

grafana_url = System.get_env("GRAFANA_URL")

# The dashboards themselves are uploaded by
# TravelingPoet.Observability.GrafanaDashboards, which files them in the
# folder by uid (PromEx's uploader names it by numeric id, which current
# Grafana ignores); PromEx keeps the deploy annotations.
config :traveling_poet, :grafana_dashboards,
  host: if(config_env() == :test, do: nil, else: grafana_url),
  token: System.get_env("GRAFANA_TOKEN"),
  folder: "Traveling Poet"

config :traveling_poet, TravelingPoet.PromEx,
  disabled: config_env() == :test,
  manual_metrics_start_delay: :no_delay,
  drop_metrics_groups: [],
  grafana:
    if(config_env() != :test and grafana_url not in [nil, ""],
      do: [
        host: grafana_url,
        auth_token: System.get_env("GRAFANA_TOKEN"),
        upload_dashboards_on_start: false,
        folder_name: "Traveling Poet",
        annotate_app_lifecycle: true
      ],
      else: :disabled
    ),
  metrics_server: :disabled
