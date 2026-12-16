defmodule TravelingPoet.Observability.GrafanaDashboardsTest do
  # The boot upload files every dashboard in the "Traveling Poet" folder by
  # folderUid. PromEx's uploader sent only a numeric folderId, which current
  # Grafana ignores, and all nine landed at the top level.
  use ExUnit.Case, async: true

  alias TravelingPoet.Observability.GrafanaDashboards

  @cfg [
    host: "https://grafana.test/",
    token: "sa-token",
    folder: "Traveling Poet",
    req_options: [plug: {Req.Test, __MODULE__}, retry: false]
  ]

  @uid GrafanaDashboards.folder_uid("Traveling Poet")

  # Grafana stand-in: the folder answers `folder_status`; every request is
  # reported back to the test.
  defp grafana(folder_status, create_status \\ 200) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = if raw == "", do: nil, else: Jason.decode!(raw)
      send(test, {:grafana, conn.method, conn.request_path, auth(conn), body})

      status =
        case {conn.method, conn.request_path} do
          {"GET", "/api/folders/" <> _} -> folder_status
          {"POST", "/api/folders"} -> create_status
          _ -> 200
        end

      conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"status" => "ok"})
    end)
  end

  defp auth(conn), do: conn |> Plug.Conn.get_req_header("authorization") |> List.first()

  defp dashboard_posts do
    receive do
      {:grafana, "POST", "/api/dashboards/db", _auth, body} -> [body | dashboard_posts()]
    after
      0 -> []
    end
  end

  test "a missing folder is created under PromEx's uid, then every dashboard is filed in it" do
    grafana(404)
    total = length(TravelingPoet.PromEx.dashboards())

    assert {:ok, ^total} = GrafanaDashboards.upload(@cfg)

    assert_received {:grafana, "GET", "/api/folders/" <> @uid, "Bearer sa-token", nil}

    assert_received {:grafana, "POST", "/api/folders", _,
                     %{"uid" => @uid, "title" => "Traveling Poet"}}

    posts = dashboard_posts()
    assert length(posts) == total

    for post <- posts do
      assert post["folderUid"] == @uid
      assert post["overwrite"] == true
      refute Map.has_key?(post["dashboard"], "id")
    end

    uids = Enum.map(posts, & &1["dashboard"]["uid"])
    assert "tpoet-fleet" in uids and "tpoet-feed" in uids
    assert length(Enum.uniq(uids)) == total
  end

  test "the folder PromEx already made is reused, not created again" do
    grafana(200)

    assert {:ok, _} = GrafanaDashboards.upload(@cfg)
    refute_received {:grafana, "POST", "/api/folders", _, _}
  end

  test "a refused folder stops the upload without raising" do
    grafana(404, 403)

    assert {:http, 403, _} = GrafanaDashboards.upload(@cfg)
    assert dashboard_posts() == []
  end

  test "idle without a Grafana host or token" do
    assert GrafanaDashboards.upload([]) == :disabled
    assert GrafanaDashboards.upload(Keyword.put(@cfg, :token, nil)) == :disabled
  end

  test "stock dashboards keep the uid PromEx first uploaded them under, so they move rather than duplicate" do
    # PromEx's uploader titled a stock dashboard "<App> - PromEx <Name> Dashboard"
    # and derived its uid from that title
    for {path, %{decoded_dashboard: d}} <- GrafanaDashboards.render_all(),
        not String.starts_with?(path, "/grafana_dashboards/") do
      name = path |> Path.basename() |> String.split(".") |> hd() |> Macro.camelize()

      assert d["uid"] ==
               TravelingPoet.PromEx.__grafana_dashboard_uid__(
                 :prom_ex,
                 path,
                 "TravelingPoet - PromEx #{name} Dashboard"
               ),
             path
    end
  end
end
