defmodule TravelingPoet.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Grafana: traces over OTLP and app logs to Loki (each idle unless
    # configured; docs/observability/grafana.md)
    TravelingPoet.Observability.setup()
    log_to_loki()

    children = [
      TravelingPoetWeb.Telemetry,
      TravelingPoet.Observability.Loki,
      TravelingPoet.Repo,
      {Ecto.Migrator,
       repos: Application.fetch_env!(:traveling_poet, :ecto_repos), skip: skip_migrations?()},
      {DNSCluster, query: Application.get_env(:traveling_poet, :dns_cluster_query) || :ignore},
      # Prometheus metrics and Grafana deploy annotations; after the
      # migrator, since its pollers read the database
      TravelingPoet.PromEx,
      # files those dashboards in their Grafana folder, once, then exits
      TravelingPoet.Observability.GrafanaDashboards,
      {Phoenix.PubSub, name: TravelingPoet.PubSub},
      {Registry, keys: :unique, name: TravelingPoet.GatewayRegistry},
      {DynamicSupervisor, name: TravelingPoet.GatewaySocketSupervisor, strategy: :one_for_one},
      # A reader's chat turn, seen through on the server (ChatTurn), and the
      # journal pages open per reader
      {DynamicSupervisor, name: TravelingPoet.ChatTurnSupervisor, strategy: :one_for_one},
      {Registry, keys: :duplicate, name: TravelingPoet.ReaderRegistry},
      # What an app-loop turn is doing right now, per reader (AppLoop.Progress)
      {Registry, keys: :unique, name: TravelingPoet.AppLoop.ProgressRegistry},
      # Daily travel/journal driver (no-op unless JOURNEY_CHECK_INTERVAL_MINUTES > 0)
      # Serializes every Nominatim call to OSM's 1 req/s policy. Onboarding and
      # settings geocode on submit too, so a ban would break signup itself.
      TravelingPoet.Geocoder.Limiter,
      # Visit-event rate counter + daily prune (see TravelingPoet.Analytics)
      TravelingPoet.Analytics.Server,
      TravelingPoet.DailyJourneyScheduler,
      # Telegram long-poller + publish notifier (no-op unless TELEGRAM_BOT_TOKEN set)
      TravelingPoet.Telegram.Poller,
      TravelingPoet.Telegram.Notifier,
      # Push notifier, to browsers and to the iOS app (no-op unless the VAPID
      # keys or the Apple key are set)
      TravelingPoet.WebPush.Notifier,
      TravelingPoet.Email.Notifier,
      # Missed-day watchdog (no-op unless FLEET_HEALTH_CHECK_INTERVAL_MINUTES > 0)
      TravelingPoet.FleetHealth.Alerter,
      # Reads connected Google Calendars for upcoming trips (no-op unless
      # CALENDAR_SYNC_INTERVAL_MINUTES > 0)
      TravelingPoet.Trips.CalendarSync,
      # Webhook mirror of the DB (no-op unless CHANGE_STREAM_POLL_SECONDS > 0
      # AND an endpoint is registered)
      TravelingPoet.ChangeStream.Worker,
      # Alice-in-Context: the event outbox and the PubSub tap (no-op unless
      # AIC_ENDPOINT and AIC_TOKEN are set)
      AliceInContext.Outbox,
      TravelingPoet.AiC.PubSubTap,
      # Retries first-entry kickoffs so a closed tab can't strand a new poet
      TravelingPoet.FirstEntry.Watchdog,
      # Sends feedback markers to the poet once the reader has gone quiet
      # (no-op unless MARKER_DELIVERY_INTERVAL_MINUTES > 0)
      TravelingPoet.Markers.Watchdog,
      # Start to serve requests, typically the last entry
      TravelingPoetWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: TravelingPoet.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    TravelingPoetWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp log_to_loki do
    if TravelingPoet.Observability.Loki.enabled?() do
      level = Application.get_env(:traveling_poet, :loki, [])[:app_log_level] || :warning
      TravelingPoet.Observability.LokiLogHandler.install(level)
    end
  end

  defp skip_migrations?() do
    # By default, sqlite migrations are run when using a release
    System.get_env("RELEASE_NAME") == nil
  end
end
