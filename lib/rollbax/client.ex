defmodule Rollbax.Client do
  @moduledoc false

  # This GenServer keeps a pre-built bare-bones version of an exception (a
  # "draft") to be reported to Rollbar, which is then filled with the data
  # related to each specific exception when such exception is being
  # reported. This GenServer is also responsible for actually sending data to
  # the Rollbar API and receiving responses from said API.

  use GenServer

  require Logger

  alias Rollbax.Item

  @name __MODULE__
  @finch_name Rollbax.Finch
  @headers [{"content-type", "application/json"}]
  @max_concurrency 20
  @max_queue_size 100
  @connect_timeout 8_000
  @pool_timeout 5_000
  @receive_timeout 15_000
  @conn_max_idle_time 60_000

  ## GenServer state

  defstruct [
    :draft,
    :url,
    :enabled,
    :conn_opts,
    :finch_pid,
    :task_supervisor,
    :rate_limit_timer,
    :rate_limit_ref,
    in_flight: MapSet.new(),
    queue: :queue.new(),
    queue_size: 0,
    rate_limited?: false
  ]

  ## Public API

  def start_link(config) do
    state = %__MODULE__{
      draft: Item.draft(config[:access_token], config[:environment], config[:custom]),
      url: config[:api_endpoint],
      enabled: config[:enabled],
      conn_opts: build_conn_opts(config)
    }

    GenServer.start_link(__MODULE__, state, name: @name)
  end

  def emit(level, timestamp, body, custom, occurrence_data)
      when is_atom(level) and is_integer(timestamp) and timestamp > 0 and is_map(body) and
             is_map(custom) and is_map(occurrence_data) do
    if pid = Process.whereis(@name) do
      event = {Atom.to_string(level), timestamp, body, custom, occurrence_data}
      GenServer.cast(pid, {:emit, event})
    else
      Logger.warning(
        "(Rollbax) Trying to report an exception but the :rollbax application has not been started",
        rollbax: false
      )
    end
  end

  ## GenServer callbacks

  def init(%{enabled: enabled} = state) when enabled != true do
    Logger.metadata(rollbax: false)
    {:ok, state}
  end

  def init(%{enabled: true} = state) do
    Logger.metadata(rollbax: false)
    Process.flag(:trap_exit, true)

    pool_opts = [
      size: @max_concurrency,
      count: 1,
      protocols: [:http1],
      conn_max_idle_time: @conn_max_idle_time,
      conn_opts: state.conn_opts
    ]

    case Finch.start_link(name: @finch_name, pools: %{default: pool_opts}) do
      {:ok, finch_pid} ->
        case Task.Supervisor.start_link() do
          {:ok, task_supervisor} ->
            {:ok, %{state | finch_pid: finch_pid, task_supervisor: task_supervisor}}

          {:error, reason} ->
            stop_child(finch_pid)
            {:stop, reason}
        end

      {:error, reason} ->
        {:stop, reason}
    end
  end

  def terminate(_reason, state) do
    cancel_rate_limit_timer(state.rate_limit_timer)
    stop_child(state.task_supervisor)
    stop_child(state.finch_pid)
    :ok
  end

  def handle_cast({:emit, _event}, %{rate_limited?: true} = state) do
    Logger.info("(Rollbax) ignored report due to rate limiting")
    {:noreply, state}
  end

  def handle_cast({:emit, _event}, %{enabled: false} = state) do
    {:noreply, state}
  end

  def handle_cast({:emit, event}, %{enabled: :log} = state) do
    Logger.info(["(Rollbax) registered report.\n", event_to_chardata(event)])
    {:noreply, state}
  end

  def handle_cast({:emit, event}, %{enabled: true} = state) do
    case compose_json(state.draft, event) do
      {:ok, payload} ->
        {:noreply, dispatch_or_enqueue(state, payload)}

      {:error, exception} ->
        Logger.error([
          "(Rollbax) failed to encode report below ",
          "for reason: ",
          Exception.message(exception),
          ?\n,
          event_to_chardata(event)
        ])

        {:noreply, state}
    end
  end

  def handle_info({ref, result}, state) when is_reference(ref) do
    if MapSet.member?(state.in_flight, ref) do
      Process.demonitor(ref, [:flush])
      state = %{state | in_flight: MapSet.delete(state.in_flight, ref)}
      state = handle_response(result, state)
      {:noreply, maybe_dispatch_next(state)}
    else
      Logger.info("(Rollbax) unexpected message: #{inspect({ref, result})}")
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    if MapSet.member?(state.in_flight, ref) do
      if reason != :normal do
        Logger.error("(Rollbax) connection error: #{inspect(reason)}")
      end

      state = %{state | in_flight: MapSet.delete(state.in_flight, ref)}
      {:noreply, maybe_dispatch_next(state)}
    else
      Logger.info("(Rollbax) unexpected message: #{inspect({:DOWN, ref, :process, pid, reason})}")
      {:noreply, state}
    end
  end

  def handle_info({:lift_rate_limiting, token}, %{rate_limit_ref: token} = state) do
    {:noreply, %{state | rate_limited?: false, rate_limit_timer: nil, rate_limit_ref: nil}}
  end

  def handle_info({:lift_rate_limiting, _stale_token}, state) do
    {:noreply, state}
  end

  def handle_info({:EXIT, pid, reason}, %{finch_pid: pid} = state) do
    {:stop, reason, %{state | finch_pid: nil}}
  end

  def handle_info({:EXIT, pid, reason}, %{task_supervisor: pid} = state) do
    {:stop, reason, %{state | task_supervisor: nil}}
  end

  def handle_info(message, state) do
    Logger.info("(Rollbax) unexpected message: #{inspect(message)}")
    {:noreply, state}
  end

  ## Helper functions

  defp build_conn_opts(config) do
    base_opts = [transport_opts: [timeout: @connect_timeout]]

    case config[:proxy] do
      nil ->
        base_opts

      proxy when is_binary(proxy) ->
        build_proxy_conn_opts(proxy, config[:api_endpoint], base_opts)

      _other ->
        raise ArgumentError, "invalid :proxy URL"
    end
  end

  defp build_proxy_conn_opts(proxy, api_endpoint, base_opts) do
    case URI.new(proxy) do
      {:ok, %URI{scheme: scheme, host: host, port: port, userinfo: userinfo}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" and
             is_integer(port) and port > 0 and port <= 65_535 ->
        proxy_scheme = if scheme == "https", do: :https, else: :http

        # Mint's forward HTTP proxy needs passive mode in proxy_opts for Finch's
        # Mint.HTTP.recv/3, while CONNECT tunneling for HTTPS targets needs active mode.
        proxy_opts =
          if target_http?(api_endpoint) do
            [mode: :passive, transport_opts: [timeout: @connect_timeout]]
          else
            [transport_opts: [timeout: @connect_timeout]]
          end

        base_opts ++
          [proxy: {proxy_scheme, host, port, proxy_opts}] ++
          proxy_auth_headers(userinfo)

      _other ->
        raise ArgumentError, "invalid :proxy URL"
    end
  end

  defp target_http?(url) when is_binary(url), do: URI.parse(url).scheme == "http"
  defp target_http?(_url), do: false

  defp proxy_auth_headers(nil), do: []
  defp proxy_auth_headers(""), do: []

  defp proxy_auth_headers(userinfo) do
    credentials =
      case String.split(userinfo, ":", parts: 2) do
        [user, pass] -> "#{decode_userinfo_part(user)}:#{decode_userinfo_part(pass)}"
        [user] -> "#{decode_userinfo_part(user)}:"
      end

    [proxy_headers: [{"proxy-authorization", "Basic " <> Base.encode64(credentials)}]]
  end

  defp decode_userinfo_part(part) do
    if valid_percent_encoding?(part) do
      URI.decode(part)
    else
      raise ArgumentError, "invalid :proxy URL"
    end
  end

  defp valid_percent_encoding?(<<?%, a, b, rest::binary>>)
       when (a in ?0..?9 or a in ?A..?F or a in ?a..?f) and
              (b in ?0..?9 or b in ?A..?F or b in ?a..?f) do
    valid_percent_encoding?(rest)
  end

  defp valid_percent_encoding?(<<?%, _rest::binary>>), do: false
  defp valid_percent_encoding?(<<_, rest::binary>>), do: valid_percent_encoding?(rest)
  defp valid_percent_encoding?(<<>>), do: true

  defp dispatch_or_enqueue(state, payload) do
    cond do
      MapSet.size(state.in_flight) < @max_concurrency ->
        dispatch(state, payload)

      state.queue_size < @max_queue_size ->
        %{
          state
          | queue: :queue.in(payload, state.queue),
            queue_size: state.queue_size + 1
        }

      true ->
        Logger.warning("(Rollbax) dropped report because the outbound queue is full")
        state
    end
  end

  defp dispatch(state, payload) do
    url = state.url

    task =
      Task.Supervisor.async_nolink(state.task_supervisor, fn ->
        send_request(url, payload)
      end)

    %{state | in_flight: MapSet.put(state.in_flight, task.ref)}
  end

  defp maybe_dispatch_next(%{rate_limited?: true} = state), do: state

  defp maybe_dispatch_next(state) do
    if MapSet.size(state.in_flight) < @max_concurrency do
      case :queue.out(state.queue) do
        {{:value, payload}, queue} ->
          %{state | queue: queue, queue_size: state.queue_size - 1}
          |> dispatch(payload)

        {:empty, _queue} ->
          state
      end
    else
      state
    end
  end

  defp send_request(url, payload) do
    Logger.metadata(rollbax: false)
    request = Finch.build(:post, url, @headers, payload)

    try do
      Finch.request(request, @finch_name,
        pool_timeout: @pool_timeout,
        receive_timeout: @receive_timeout
      )
    rescue
      exception -> {:error, exception}
    catch
      :exit, reason -> {:error, {:exit, reason}}
    end
  end

  defp handle_response(
         {:ok, %Finch.Response{status: status, headers: headers, body: body}},
         state
       ) do
    if status != 200 do
      Logger.error("(Rollbax) unexpected API status: #{status}")
    end

    Logger.debug("(Rollbax) API headers: #{inspect(headers)}")

    state =
      if status == 429 do
        maybe_rate_limit(state, headers)
      else
        state
      end

    case Jason.decode(body) do
      {:ok, %{"err" => 1, "message" => message}} when is_binary(message) ->
        Logger.error("(Rollbax) API returned an error: #{inspect(message)}")

      {:ok, response} ->
        Logger.debug("(Rollbax) API response: #{inspect(response)}")

      {:error, _} ->
        Logger.error("(Rollbax) API returned malformed JSON: #{inspect(body)}")
    end

    state
  end

  defp handle_response({:error, reason}, state) do
    Logger.error("(Rollbax) connection error: #{inspect(unwrap_error(reason))}")
    state
  end

  # Finch.TransportError and Finch.HTTPError exist in Finch >= 0.22 but not 0.19, so match
  # struct modules dynamically rather than expanding struct literals at compile time.
  defp unwrap_error(%{__struct__: mod, reason: reason})
       when mod in [
              Mint.TransportError,
              Mint.HTTPError,
              Finch.Error,
              Finch.TransportError,
              Finch.HTTPError
            ] do
    reason
  end

  defp unwrap_error(reason), do: reason

  defp maybe_rate_limit(state, headers) do
    with {_name, value} when is_binary(value) <-
           Enum.find(headers, fn {name, _val} ->
             String.downcase(name) == "x-rate-limit-remaining-seconds"
           end),
         {remaining_seconds, ""} when remaining_seconds >= 0 <-
           Integer.parse(String.trim(value)) do
      cancel_rate_limit_timer(state.rate_limit_timer)
      token = make_ref()
      timer = Process.send_after(self(), {:lift_rate_limiting, token}, remaining_seconds * 1_000)

      %{
        state
        | rate_limited?: true,
          rate_limit_timer: timer,
          rate_limit_ref: token,
          queue: :queue.new(),
          queue_size: 0
      }
    else
      _other -> state
    end
  end

  defp cancel_rate_limit_timer(nil), do: :ok
  defp cancel_rate_limit_timer(timer), do: Process.cancel_timer(timer)

  defp stop_child(nil), do: :ok

  defp stop_child(pid) do
    Supervisor.stop(pid, :shutdown)
  catch
    :exit, _ -> :ok
  end

  defp compose_json(draft, event) do
    draft
    |> Item.compose(event)
    |> Jason.encode_to_iodata()
  end

  defp event_to_chardata({level, timestamp, body, custom, occurrence_data}) do
    [
      inspect(body),
      "\nLevel: ",
      level,
      "\nTimestamp: ",
      Integer.to_string(timestamp),
      "\nCustom data: ",
      inspect(custom),
      "\nOccurrence data: ",
      inspect(occurrence_data)
    ]
  end
end
