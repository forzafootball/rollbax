defmodule Rollbax.ClientViaProxyTest do
  use ExUnit.RollbaxCase

  alias Rollbax.Client

  setup_all do
    {:ok, pid} =
      start_rollbax_client(
        "token1",
        "test",
        %{proxied: "yes"},
        "http://localhost:5005",
        "http://localhost:7004"
      )

    on_exit(fn ->
      ensure_rollbax_client_down(pid)
    end)
  end

  setup do
    {:ok, _} = RollbarAPI.start(self(), 7004)
    on_exit(&RollbarAPI.stop/0)
  end

  describe "with :proxy" do
    test "client sends message to proxy server" do
      body = %{"message" => %{"body" => "pass"}}
      occurrence_data = %{"server" => %{"host" => "example.net"}}
      :ok = Client.emit(:warn, System.system_time(:second), body, _custom = %{}, occurrence_data)

      assert_receive {:api_request, body}
      json_body = Jason.decode!(body)
      assert json_body["data"]["server"] == %{"host" => "example.net"}
      assert json_body["data"]["custom"] == %{"proxied" => "yes"}
    end
  end
end

defmodule Rollbax.ClientViaAuthenticatedProxyTest do
  use ExUnit.RollbaxCase

  alias Rollbax.Client

  setup_all do
    {:ok, pid} =
      start_rollbax_client(
        "token1",
        "test",
        %{proxied: "auth"},
        "http://localhost:5005",
        "http://user%40example:p%3Ass@localhost:7005"
      )

    on_exit(fn ->
      ensure_rollbax_client_down(pid)
    end)
  end

  setup do
    {:ok, _} = RollbarAPI.start(self(), 7005)
    on_exit(&RollbarAPI.stop/0)
  end

  test "sends Basic proxy-authorization header decoded from proxy userinfo" do
    body = %{"message" => %{"body" => "auth-pass"}}
    :ok = Client.emit(:warn, System.system_time(:second), body, %{}, %{})

    expected_header = "Basic " <> Base.encode64("user@example:p:ss")
    assert_receive {:proxy_authorization, ^expected_header}
    assert_receive {:api_request, raw_body}
    assert Jason.decode!(raw_body)["data"]["custom"] == %{"proxied" => "auth"}
  end
end
