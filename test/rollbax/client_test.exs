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

    log =
      capture_log(fn ->
        payload = %{"message" => %{"body" => "miss"}}
        :ok = Client.emit(:error, System.system_time(:second), payload, %{}, %{})
      end)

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

    assert log =~ "unexpected API status: 429"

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

  test "errors from the API are logged" do
    log =
      capture_log(fn ->
        :ok = Client.emit(:error, System.system_time(:second), %{}, %{return_error?: true}, %{})
        assert_performed_request()
      end)

    assert log =~ ~s{[error] (Rollbax) unexpected API status: 400}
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

  test "drops reports with a warning when the outbound queue is full" do
    body = %{"message" => %{"body" => "burst"}}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        Enum.each(1..20, fn _ ->
          :ok = Client.emit(:error, System.system_time(:second), body, %{delay_ms: 250}, %{})
        end)

        Enum.each(1..101, fn _ ->
          :ok = Client.emit(:error, System.system_time(:second), body, %{delay_ms: 0}, %{})
        end)

        _state = :sys.get_state(Client)
        Logger.flush()
      end)

    assert log =~ "[warning] (Rollbax) dropped report because the outbound queue is full"

    Enum.each(1..120, fn _ ->
      assert_performed_request()
    end)

    refute_receive {:api_request, _body}
  end

  describe "invalid :proxy configuration" do
    for invalid_proxy <- ["not-a-url", "ftp://localhost:7004", "http://", :invalid] do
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
