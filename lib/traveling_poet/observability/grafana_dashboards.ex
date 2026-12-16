defmodule TravelingPoet.Observability.GrafanaDashboards do
  @moduledoc """
  Uploads the PromEx dashboards (stock and `priv/grafana_dashboards`) into
  the "Traveling Poet" folder in Grafana, once at boot.

  PromEx's own uploader names the folder only by its numeric `folderId`,
  which current Grafana (Grafana Cloud, 2026) ignores, so every dashboard
  landed at the top level. This one names it by `folderUid`. The folder
  uid is the same one PromEx derives from the folder title, so the folder
  PromEx created is reused, and re-posting a dashboard under its uid
  moves it in. PromEx still annotates deploys.

  Idle unless GRAFANA_URL and GRAFANA_TOKEN are set. Never raises: a
  failure is logged and the app boots on.
  """

  use Task, restart: :temporary

  require Logger

  alias PromEx.DashboardRenderer

  @prom_ex TravelingPoet.PromEx

  def start_link(_), do: Task.start_link(fn -> upload() end)

  @doc "Upload every dashboard; returns `{:ok, count}`, `:disabled` or `{:error, reason}`."
  def upload(cfg \\ config()) do
    if enabled?(cfg), do: do_upload(cfg), else: :disabled
  rescue
    e ->
      Logger.warning("Grafana dashboards not uploaded: #{Exception.message(e)}")
      {:error, Exception.message(e)}
  end

  @doc "The folder's uid, as PromEx derives it from the title."
  def folder_uid(title), do: :md5 |> :crypto.hash(title) |> Base.encode16()

  @doc "Every dashboard PromEx is configured with, rendered as PromEx renders it."
  def render_all do
    for dashboard <- @prom_ex.dashboards() do
      {otp_app, path} =
        case dashboard do
          {app, path} -> {app, path}
          {app, path, _opts} -> {app, path}
        end

      {path, render(otp_app, path)}
    end
  end

  defp render(otp_app, path) do
    otp_app
    |> DashboardRenderer.build(path, :traveling_poet)
    |> DashboardRenderer.merge_assigns(otp_app: :traveling_poet)
    |> DashboardRenderer.merge_assigns(@prom_ex.dashboard_assigns())
    |> DashboardRenderer.merge_assigns(
      title: "TravelingPoet - PromEx #{stock_name(path)} Dashboard"
    )
    |> DashboardRenderer.render_dashboard(@prom_ex)
    |> DashboardRenderer.decode_dashboard()
  end

  # "/application.json.eex" -> "Application", as PromEx titles a stock dashboard
  defp stock_name(path) do
    path |> Path.basename() |> String.split(".") |> hd() |> Macro.camelize()
  end

  defp do_upload(cfg) do
    title = cfg[:folder] || "Traveling Poet"
    uid = folder_uid(title)

    with :ok <- ensure_folder(cfg, uid, title) do
      results =
        for {path, rendered} <- render_all() do
          case rendered do
            %{valid_json?: true, decoded_dashboard: d} -> post_dashboard(cfg, uid, path, d)
            %{error: error} -> {:error, {path, error}}
          end
        end

      case Enum.reject(results, &(&1 == :ok)) do
        [] ->
          Logger.info(
            "Grafana: #{length(results)} dashboards uploaded to folder #{inspect(title)}"
          )

          {:ok, length(results)}

        failed ->
          Logger.warning(
            "Grafana: #{length(failed)} of #{length(results)} dashboards failed: #{inspect(failed)}"
          )

          {:error, failed}
      end
    else
      error ->
        Logger.warning(
          "Grafana dashboards not uploaded, folder #{inspect(title)}: #{inspect(error)}"
        )

        error
    end
  end

  defp ensure_folder(cfg, uid, title) do
    case Req.get(req(cfg, "/api/folders/#{uid}")) do
      {:ok, %{status: 200}} ->
        :ok

      {:ok, %{status: 404}} ->
        case Req.post(req(cfg, "/api/folders"), json: %{uid: uid, title: title}) do
          {:ok, %{status: s}} when s in 200..299 -> :ok
          other -> failure(other)
        end

      other ->
        failure(other)
    end
  end

  defp post_dashboard(cfg, folder_uid, path, dashboard) do
    body = %{
      dashboard: Map.delete(dashboard, "id"),
      folderUid: folder_uid,
      overwrite: true,
      message: "Uploaded by Traveling Poet at boot"
    }

    case Req.post(req(cfg, "/api/dashboards/db"), json: body) do
      {:ok, %{status: s}} when s in 200..299 -> :ok
      other -> {:error, {path, failure(other)}}
    end
  end

  defp failure({:ok, %{status: status, body: body}}), do: {:http, status, body}
  defp failure({:error, e}), do: {:error, Exception.message(e)}

  defp req(cfg, path) do
    Req.new(
      [
        url: String.trim_trailing(cfg[:host], "/") <> path,
        auth: {:bearer, cfg[:token]},
        receive_timeout: 15_000
      ] ++ (cfg[:req_options] || [])
    )
  end

  defp enabled?(cfg), do: cfg[:host] not in [nil, ""] and cfg[:token] not in [nil, ""]

  defp config, do: Application.get_env(:traveling_poet, :grafana_dashboards, [])
end
