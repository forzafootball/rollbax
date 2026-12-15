defmodule Rollbax.ClientTest do
  use ExUnit.RollbaxCase

  alias Rollbax.Client

  setup_all do
    {:ok, pid} = start_rollbax_client("token1", "test", %{qux: "custom"})

    on_exit(fn ->
      ensure_rollbax_client_down(pid)
    end)
  end

  setup do
    {:ok, _} = RollbarAPI.start(self())
    on_exit(&RollbarAPI.stop/0)
  end

  describe "emit/5" do
    test "fills in the right data" do
      body = %{"message" => %{"body" => "pass"}}
      custom = %{foo: "bar"}
      :ok = Client.emit(:warn, System.system_time(:second), body, custom, %{})

      assert %{
               "access_token" => "token1",
               "data" => %{
                 "environment" => "test",
                 "level" => "warn",
                 "body" => %{"message" => %{"body" => "pass"}},
                 "custom" => %{"foo" => "bar", "qux" => "custom"}
               }
             } = assert_performed_request()
    end

    test "gives precedence to custom values over global ones" do
      body = %{"message" => %{"body" => "pass"}}
      custom = %{qux: "overridden", quux: "another"}
      :ok = Client.emit(:warn, System.system_time(:second), body, custom, %{})

      assert assert_performed_request()["data"]["custom"] ==
               %{"qux" => "overridden", "quux" => "another"}
    end

    test "gives precedence to user occurrence data over data from Rollbax" do
      body = %{"message" => %{"body" => "pass"}}
      occurrence_data = %{"server" => %{"host" => "example.net"}}
      :ok = Client.emit(:warn, System.system_time(:second), body, _custom = %{}, occurrence_data)

      assert assert_performed_request()["data"]["server"] == %{"host" => "example.net"}
    end

    test "sends the expected gen_cast tuple to the registered client process" do
      pid = Process.whereis(Client)
      :erlang.trace(pid, true, [:receive])

      timestamp = System.system_time(:second)
      body = %{"message" => %{"body" => "traced"}}
      custom = %{foo: "bar"}
      occurrence_data = %{"uuid" => "abc"}

      try do
        :ok = Client.emit(:error, timestamp, body, custom, occurrence_data)

        assert_receive {:trace, ^pid, :receive,
                        {:"$gen_cast",
                         {:emit, {"error", ^timestamp, ^body, ^custom, ^occurrence_data}}}}
      after
        :erlang.trace(pid, false, [:receive])
      end

      assert_performed_request()
    end

    test "sets rollbax: false logger metadata in worker process executing Finch.request/3" do
      handler_id = {:rollbax_worker_metadata_test, make_ref()}
      test_pid = self()

      :ok =
        :telemetry.attach(
          handler_id,
          [:finch, :request, :start],
          &Rollbax.TestTelemetryHandler.handle_event/4,
          test_pid
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      body = %{"message" => %{"body" => "worker metadata"}}
      :ok = Client.emit(:error, System.system_time(:second), body, %{delay_ms: 0}, %{})

      assert_performed_request()
      assert_receive {:finch_worker_metadata, false}
    end
  end

  test "mass sending" do
    body = %{"message" => %{"body" => "pass"}}

    Enum.each(1..60, fn _ ->
      :ok = Client.emit(:error, System.system_time(:second), body, %{}, %{})
    end)

    Enum.each(1..60, fn _ ->
      assert_performed_request()
    end)
  end

  test "endpoint is down" do
    :ok = RollbarAPI.stop()

    handler_id = :rollbax_test_endpoint_down_handler
    :ok = :logger.add_handler(handler_id, Rollbax.TestLoggerHandler, %{config: self()})
    on_exit(fn -> :logger.remove_handler(handler_id) end)

    log =
      capture_log(fn ->
        payload = %{"message" => %{"body" => "miss"}}
        :ok = Client.emit(:error, System.system_time(:second), payload, %{}, %{})
      end)

    assert_receive {:logger_event, %{meta: %{rollbax: false}}}
    assert log =~ "[error] (Rollbax) connection error: :econnrefused"
    refute_receive {:api_request, _body}
  end

  test "rate limiting" do
    body = %{"message" => %{"body" => "pass"}}

    log =
      capture_log(fn ->
        :ok =
          Client.emit(:error, System.system_time(:second), body, %{rate_limit_seconds: "1"}, %{})
      end)

    assert log =~ ~r/unexpected API status: 429\b(?!\/)/

    assert_performed_request()

    Process.sleep(100)

    log =
      capture_log(fn ->
        :ok = Client.emit(:error, System.system_time(:second), body, %{}, %{})
      end)

    assert log =~ "(Rollbax) ignored report due to rate limiting"
    refute_receive {:api_request, _body}

    Process.sleep(1000)

    :ok = Client.emit(:error, System.system_time(:second), body, %{}, %{})

    assert_performed_request()
  end

  test "overlapping 429 responses clear pending queue and honor replacement deadline" do
    body = %{"message" => %{"body" => "overlap"}}

    :ok =
      Client.emit(
        :error,
        System.system_time(:second),
        body,
        %{hold?: true, delay_ms: 0, rate_limit_seconds: "1", tag: "first_429"},
        %{}
      )

    :ok =
      Client.emit(
        :error,
        System.system_time(:second),
        body,
        %{hold?: true, delay_ms: 0, rate_limit_seconds: "2", tag: "second_429"},
        %{}
      )

    Enum.each(1..18, fn idx ->
      :ok =
        Client.emit(
          :error,
          System.system_time(:second),
          body,
          %{hold?: true, delay_ms: 0, tag: "filler_#{idx}"},
          %{}
        )
    end)

    held =
      Map.new(1..20, fn _ ->
        assert_receive {:api_request_arrived, pid, ref, raw_body}
        tag = Jason.decode!(raw_body)["data"]["custom"]["tag"]
        {tag, {pid, ref}}
      end)

    Enum.each(1..5, fn idx ->
      :ok =
        Client.emit(
          :error,
          System.system_time(:second),
          body,
          %{delay_ms: 0, tag: "queued_#{idx}"},
          %{}
        )
    end)

    _state = :sys.get_state(Client)
    refute_receive {:api_request_arrived, _, _, _}

    {first_pid, first_ref} = Map.fetch!(held, "first_429")
    {second_pid, second_ref} = Map.fetch!(held, "second_429")

    ExUnit.CaptureLog.capture_log(fn ->
      send(first_pid, {:release, first_ref})
      assert_performed_request()
      Process.sleep(400)

      send(second_pid, {:release, second_ref})
      assert_performed_request()

      for {tag, {pid, ref}} <- held, tag not in ["first_429", "second_429"] do
        send(pid, {:release, ref})
      end

      Enum.each(1..18, fn _ ->
        payload = assert_performed_request()
        refute String.starts_with?(payload["data"]["custom"]["tag"], "queued_")
      end)

      Logger.flush()
    end)

    # Wait past both the first 1s expiry and >1s past the second 429, while still inside its 2s window.
    Process.sleep(1_200)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        :ok = Client.emit(:error, System.system_time(:second), body, %{tag: "suppressed"}, %{})
        _state = :sys.get_state(Client)
        Logger.flush()
      end)

    assert log =~ "(Rollbax) ignored report due to rate limiting"
    refute_receive {:api_request, _body}

    Process.sleep(1_000)

    :ok =
      Client.emit(
        :error,
        System.system_time(:second),
        body,
        %{delay_ms: 0, tag: "recovered"},
        %{}
      )

    assert %{"data" => %{"custom" => %{"tag" => "recovered"}}} = assert_performed_request()
    Process.sleep(50)
    _state = :sys.get_state(Client)
    refute_receive {:api_request, _body}
  end

  test "errors from the API are logged" do
    log =
      capture_log(fn ->
        :ok = Client.emit(:error, System.system_time(:second), %{}, %{return_error?: true}, %{})
        assert_performed_request()
      end)

    assert log =~ ~r/\[error\] \(Rollbax\) unexpected API status: 400\b(?!\/)/
    assert log =~ ~s{[error] (Rollbax) API returned an error: "that was a bad request"}
  end

  test "malformed JSON response from the API is logged" do
    log =
      capture_log(fn ->
        :ok =
          Client.emit(
            :error,
            System.system_time(:second),
            %{},
            %{return_malformed_json?: true},
            %{}
          )

        assert_performed_request()
      end)

    assert log =~ ~s{[error] (Rollbax) API returned malformed JSON: "not valid json"}
  end

  test "invalid item failure" do
    log =
      capture_log(fn ->
        payload = %{"message" => %{"body" => <<208>>}}
        :ok = Client.emit(:error, System.system_time(:second), payload, %{}, %{})
        refute_receive {:api_request, _body}
      end)

    assert log =~ "[error] (Rollbax) failed to encode report below for reason: invalid byte 0xD0"

    assert log =~ ~r"""
           %{"message" => %{"body" => <<208>>}}
           Level: error
           Timestamp: \d+
           Custom data: %{}
           Occurrence data: %{}
           """
  end

  test "GenServer stays responsive during slow API responses" do
    slow_body = %{"message" => %{"body" => "slow"}}
    fast_body = %{"message" => %{"body" => "fast"}}

    :ok = Client.emit(:error, System.system_time(:second), slow_body, %{delay_ms: 400}, %{})

    started_at = System.monotonic_time(:millisecond)
    _state = :sys.get_state(Client)
    elapsed_ms = System.monotonic_time(:millisecond) - started_at
    assert elapsed_ms < 200

    :ok = Client.emit(:error, System.system_time(:second), fast_body, %{delay_ms: 0}, %{})

    assert %{"data" => %{"body" => ^fast_body}} = assert_performed_request()
    assert %{"data" => %{"body" => ^slow_body}} = assert_performed_request()
  end

  test "bounds concurrency to 20 active workers and 100 queued slots before dropping with warning" do
    body = %{"message" => %{"body" => "burst"}}

    Enum.each(1..20, fn idx ->
      :ok =
        Client.emit(
          :error,
          System.system_time(:second),
          body,
          %{hold?: true, delay_ms: 0, idx: idx},
          %{}
        )
    end)

    held =
      for _ <- 1..20 do
        assert_receive {:api_request_arrived, pid, ref, _raw_body}
        {pid, ref}
      end

    queue_log =
      ExUnit.CaptureLog.capture_log(fn ->
        Enum.each(21..120, fn idx ->
          :ok =
            Client.emit(:error, System.system_time(:second), body, %{delay_ms: 0, idx: idx}, %{})
        end)

        _state = :sys.get_state(Client)
        Logger.flush()
      end)

    assert queue_log == ""
    refute_receive {:api_request_arrived, _, _, _}
    refute_receive {:api_request, _body}

    overflow_log =
      ExUnit.CaptureLog.capture_log(fn ->
        :ok =
          Client.emit(:error, System.system_time(:second), body, %{delay_ms: 0, idx: 121}, %{})

        _state = :sys.get_state(Client)
        Logger.flush()
      end)

    assert overflow_log =~ "[warning] (Rollbax) dropped report because the outbound queue is full"

    for {pid, ref} <- held do
      send(pid, {:release, ref})
    end

    delivered_indices =
      Enum.map(1..120, fn _ ->
        assert_performed_request()["data"]["custom"]["idx"]
      end)

    assert Enum.sort(delivered_indices) == Enum.to_list(1..120)
    refute_receive {:api_request, _body}
  end

  test "reclaims dispatch slot and drains queued work after abnormal worker exit" do
    handler_id = {:rollbax_worker_pid_test, make_ref()}

    :ok =
      :telemetry.attach(
        handler_id,
        [:finch, :request, :start],
        &Rollbax.TestTelemetryHandler.handle_worker_pid/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    body = %{"message" => %{"body" => "worker-crash"}}

    Enum.each(1..20, fn idx ->
      :ok =
        Client.emit(
          :error,
          System.system_time(:second),
          body,
          %{hold?: true, delay_ms: 0, idx: idx},
          %{}
        )
    end)

    held =
      for _ <- 1..20 do
        assert_receive {:api_request_arrived, pid, ref, _raw_body}
        {pid, ref}
      end

    worker_pids =
      for _ <- 1..20 do
        assert_receive {:finch_worker_pid, worker_pid}
        worker_pid
      end

    :ok =
      Client.emit(
        :error,
        System.system_time(:second),
        body,
        %{delay_ms: 0, tag: "queued_after_crash"},
        %{}
      )

    [worker_pid | _] = worker_pids

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        Process.exit(worker_pid, :kill)

        assert %{"data" => %{"custom" => %{"tag" => "queued_after_crash"}}} =
                 assert_performed_request()

        Logger.flush()
      end)

    assert log =~ "[error] (Rollbax) connection error: :killed"

    for {pid, ref} <- held do
      send(pid, {:release, ref})
    end

    Enum.each(1..20, fn _ ->
      assert_performed_request()
    end)
  end

  describe "invalid :proxy configuration" do
    for invalid_proxy <- [
          "not-a-url",
          "ftp://localhost:7004",
          "http://",
          "http://localhost:invalid",
          "http://invalid host:8080",
          "http://localhost:0",
          "http://localhost:65536",
          :invalid
        ] do
      test "raises ArgumentError for #{inspect(invalid_proxy)}" do
        assert_raise ArgumentError, ~r/invalid :proxy URL/, fn ->
          Client.start_link(
            api_endpoint: "http://localhost:4004",
            access_token: "token1",
            environment: "test",
            enabled: true,
            custom: %{},
            proxy: unquote(invalid_proxy)
          )
        end
      end
    end

    for invalid_auth_proxy <- [
          "ftp://secret_user:secret_pass@proxy.example.com:8080",
          "http://secret_user:secret_pass@localhost:invalid",
          "http://secret_user:secret%ZZ@localhost:7004",
          "http://secret_user:pass%@localhost:7004"
        ] do
      test "does not expose credentials in ArgumentError for #{inspect(invalid_auth_proxy)}" do
        error =
          assert_raise ArgumentError, fn ->
            Client.start_link(
              api_endpoint: "http://localhost:4004",
              access_token: "token1",
              environment: "test",
              enabled: true,
              custom: %{},
              proxy: unquote(invalid_auth_proxy)
            )
          end

        message = Exception.message(error)
        assert message =~ "invalid :proxy URL"
        refute message =~ "secret_user"
        refute message =~ "secret_pass"
        refute message =~ "secret%ZZ"
        refute message =~ "pass%"
      end
    end
  end
end

defmodule Rollbax.ClientModesTest do
  use ExUnit.RollbaxCase

  alias Rollbax.Client

  setup do
    {:ok, _} = RollbarAPI.start(self())
    on_exit(&RollbarAPI.stop/0)
  end

  test "enabled: :log logs reports with rollbax: false metadata without starting Rollbax.Finch" do
    {:ok, pid} =
      Client.start_link(
        api_endpoint: "http://localhost:4004",
        access_token: nil,
        environment: "test",
        enabled: :log,
        custom: %{}
      )

    on_exit(fn -> ensure_rollbax_client_down(pid) end)

    assert Process.whereis(Rollbax.Finch) == nil

    handler_id = :rollbax_test_metadata_handler
    test_pid = self()
    :ok = :logger.add_handler(handler_id, Rollbax.TestLoggerHandler, %{config: test_pid})
    on_exit(fn -> :logger.remove_handler(handler_id) end)

    body = %{"message" => %{"body" => "logged only"}}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        :ok = Client.emit(:error, System.system_time(:second), body, %{}, %{})
        _state = :sys.get_state(Client)
        Logger.flush()
      end)

    assert_receive {:logger_event, %{meta: %{rollbax: false}}}
    assert log =~ "(Rollbax) registered report."
    assert log =~ "logged only"
    refute_receive {:api_request, _body}
  end

  test "enabled: false ignores reports without starting Rollbax.Finch" do
    {:ok, pid} =
      Client.start_link(
        api_endpoint: "http://localhost:4004",
        access_token: nil,
        environment: "test",
        enabled: false,
        custom: %{}
      )

    on_exit(fn -> ensure_rollbax_client_down(pid) end)

    assert Process.whereis(Rollbax.Finch) == nil

    body = %{"message" => %{"body" => "ignored"}}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        :ok = Client.emit(:error, System.system_time(:second), body, %{}, %{})
        _state = :sys.get_state(Client)
        Logger.flush()
      end)

    assert log == ""
    refute_receive {:api_request, _body}
  end

  test "stops Rollbax.Client when linked Rollbax.Finch exits" do
    Process.flag(:trap_exit, true)

    {:ok, client_pid} = start_rollbax_client("token1", "test")
    finch_supervisor = Process.whereis(Rollbax.Finch.Supervisor)
    assert is_pid(finch_supervisor)
    assert is_pid(Process.whereis(Rollbax.Finch))

    client_ref = Process.monitor(client_pid)
    :ok = Supervisor.stop(finch_supervisor, :shutdown)

    assert_receive {:DOWN, ^client_ref, :process, ^client_pid, :shutdown}
    assert_receive {:EXIT, ^client_pid, :shutdown}
    assert Process.whereis(Client) == nil
    assert Process.whereis(Rollbax.Finch) == nil
  end

  test "emit/5 logs warning when client is not started" do
    assert Process.whereis(Client) == nil

    handler_id = :rollbax_test_unstarted_handler
    test_pid = self()
    :ok = :logger.add_handler(handler_id, Rollbax.TestLoggerHandler, %{config: test_pid})
    on_exit(fn -> :logger.remove_handler(handler_id) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        Client.emit(:error, System.system_time(:second), %{}, %{}, %{})
        Logger.flush()
      end)

    assert_receive {:logger_event, %{meta: %{rollbax: false}}}
    assert log =~ "the :rollbax application has not been started"
  end
end

defmodule Rollbax.TestLoggerHandler do
  def log(event, %{config: test_pid}) do
    send(test_pid, {:logger_event, event})
  end
end

defmodule Rollbax.TestTelemetryHandler do
  def handle_event(_event, _measurements, _metadata, test_pid) do
    send(test_pid, {:finch_worker_metadata, Logger.metadata()[:rollbax]})
  end

  def handle_worker_pid(_event, _measurements, _metadata, test_pid) do
    send(test_pid, {:finch_worker_pid, self()})
  end
end
