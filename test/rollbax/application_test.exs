defmodule Rollbax.ApplicationTest do
  use ExUnit.RollbaxCase

  setup do
    {:ok, _} = Application.ensure_all_started(:jason)
    _ = Application.stop(:rollbax)
    :ok = Rollbax.Logger.detach()

    prev_env = Application.get_all_env(:rollbax)
    {:ok, _pid} = RollbarAPI.start(self())

    on_exit(fn ->
      RollbarAPI.stop()
      ExUnit.CaptureLog.capture_log(fn -> _ = Application.stop(:rollbax) end)
      :ok = Rollbax.Logger.detach()

      for {key, _value} <- Application.get_all_env(:rollbax) do
        Application.delete_env(:rollbax, key)
      end

      for {key, value} <- prev_env do
        Application.put_env(:rollbax, key, value)
      end
    end)

    :ok
  end

  test "attaches on start, detaches on stop, and re-attaches cleanly on restart when enable_crash_reports is true" do
    Application.put_env(:rollbax, :enabled, true)
    Application.put_env(:rollbax, :access_token, "token1")
    Application.put_env(:rollbax, :environment, "test")
    Application.put_env(:rollbax, :api_endpoint, "http://localhost:4004")
    Application.put_env(:rollbax, :enable_crash_reports, true)

    assert :ok = Application.start(:rollbax)
    assert primary_filter_count() == 1

    capture_log(fn ->
      spawn(fn -> raise "first crash" end)

      data = assert_performed_request()["data"]
      assert data["body"]["trace"]["exception"]["message"] == "first crash"
      refute_receive {:api_request, _body}
    end)

    ExUnit.CaptureLog.capture_log(fn ->
      assert :ok = Application.stop(:rollbax)
    end)

    assert primary_filter_count() == 0

    capture_log(fn ->
      spawn(fn -> raise "while stopped" end)
      refute_receive {:api_request, _body}
    end)

    assert :ok = Application.start(:rollbax)
    assert primary_filter_count() == 1

    capture_log(fn ->
      spawn(fn -> raise "second crash" end)

      data = assert_performed_request()["data"]
      assert data["body"]["trace"]["exception"]["message"] == "second crash"
      refute_receive {:api_request, _body}
    end)
  end

  test "does not attach primary filter when enable_crash_reports is false" do
    Application.put_env(:rollbax, :enabled, :log)
    Application.put_env(:rollbax, :enable_crash_reports, false)

    assert :ok = Application.start(:rollbax)
    assert primary_filter_count() == 0
  end

  test "uses reporters supplied by config_callback without mutating application env" do
    defmodule Elixir.CallbackReporter do
      @behaviour Rollbax.Reporter

      def handle_event(:error, {_pid, ~c"Error in process " ++ _, _data} = event) do
        send(:application_callback_test, {:callback_reporter, event})
        :ignore
      end

      def handle_event(_type, _event), do: :next
    end

    defmodule Elixir.CallbackConfig do
      def configure(config) do
        Keyword.put(config, :reporters, [CallbackReporter])
      end
    end

    Process.register(self(), :application_callback_test)

    Application.put_env(:rollbax, :enabled, :log)
    Application.put_env(:rollbax, :enable_crash_reports, true)
    Application.put_env(:rollbax, :reporters, [Rollbax.Reporter.Standard])
    Application.put_env(:rollbax, :config_callback, {CallbackConfig, :configure})

    assert :ok = Application.start(:rollbax)
    assert Application.get_env(:rollbax, :reporters) == [Rollbax.Reporter.Standard]

    capture_log(fn ->
      spawn(fn -> raise "callback crash" end)
      assert_receive {:callback_reporter, {_pid, ~c"Error in process " ++ _, _data}}
    end)
  after
    if Process.whereis(:application_callback_test) == self() do
      Process.unregister(:application_callback_test)
    end

    purge_module(CallbackReporter)
    purge_module(CallbackConfig)
  end

  test "does not leave primary filter attached when startup fails" do
    Application.put_env(:rollbax, :enabled, true)
    Application.put_env(:rollbax, :access_token, "token1")
    Application.put_env(:rollbax, :environment, "test")
    Application.put_env(:rollbax, :enable_crash_reports, true)
    Application.put_env(:rollbax, :proxy, "ftp://invalid.proxy")

    capture_log(fn ->
      assert {:error, _reason} = Application.start(:rollbax)
    end)

    assert primary_filter_count() == 0
  end
end
