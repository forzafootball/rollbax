Logger.configure(level: :info)
{:ok, _} = Application.ensure_all_started(:finch)
{:ok, _} = Application.ensure_all_started(:bandit)
ExUnit.start()

defmodule ExUnit.RollbaxCase do
  use ExUnit.CaseTemplate

  using _ do
    quote do
      import unquote(__MODULE__)
    end
  end

  def start_rollbax_client(
        token,
        env,
        custom \\ %{},
        api_endpoint \\ "http://localhost:4004",
        proxy \\ nil
      ) do
    Rollbax.Client.start_link(
      api_endpoint: api_endpoint,
      access_token: token,
      environment: env,
      enabled: true,
      custom: custom,
      proxy: proxy
    )
  end

  def ensure_rollbax_client_down(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    end
  end

  def capture_log(fun) do
    ExUnit.CaptureLog.capture_log(fn ->
      fun.()
      Process.sleep(200)
      Logger.flush()
    end)
  end

  def assert_performed_request() do
    assert_receive {:api_request, body}
    Jason.decode!(body)
  end

  def primary_filter_count() do
    Enum.count(:logger.get_primary_config().filters, fn {id, _filter} -> id == Rollbax.Logger end)
  end

  def purge_module(module) do
    :code.delete(module)
    :code.purge(module)
  end
end

defmodule RollbarAPI do
  alias Plug.Conn

  import Conn

  @supervisor __MODULE__.Supervisor

  def start(pid, port \\ 4004) do
    children = [
      {Bandit, plug: {__MODULE__, [test: pid]}, scheme: :http, port: port, startup_log: false}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: @supervisor)
  end

  def stop() do
    case Process.whereis(@supervisor) do
      nil -> :ok
      pid -> Supervisor.stop(pid, :normal)
    end
  catch
    :exit, _ -> :ok
  end

  def init(opts) do
    Keyword.fetch!(opts, :test)
  end

  def call(%Conn{method: "POST"} = conn, test) do
    {:ok, body, conn} = read_body(conn)
    custom = Jason.decode!(body)["data"]["custom"] || %{}
    delay_ms = Map.get(custom, "delay_ms", 30)

    if custom["hold?"] do
      ref = make_ref()
      send(test, {:api_request_arrived, self(), ref, body})

      receive do
        {:release, ^ref} -> :ok
      after
        5_000 -> :ok
      end
    end

    if delay_ms > 0 do
      Process.sleep(delay_ms)
    end

    case get_req_header(conn, "proxy-authorization") do
      [auth | _] -> send(test, {:proxy_authorization, auth})
      [] -> :ok
    end

    send(test, {:api_request, body})

    cond do
      custom["return_error?"] ->
        send_resp(conn, 400, ~s({"err": 1, "message": "that was a bad request"}))

      custom["return_malformed_json?"] ->
        send_resp(conn, 200, "not valid json")

      rate_limit_seconds = custom["rate_limit_seconds"] ->
        conn
        |> put_resp_header("x-rate-limit-remaining-seconds", rate_limit_seconds)
        |> send_resp(429, "{}")

      true ->
        send_resp(conn, 200, "{}")
    end
  end

  def call(conn, _test) do
    send_resp(conn, 404, "Not Found")
  end
end
