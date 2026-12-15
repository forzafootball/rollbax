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

defmodule Rollbax.ClientViaHttpsTargetProxyTest do
  use ExUnit.RollbaxCase

  alias Rollbax.Client

  test "reports a rejected HTTPS CONNECT without waiting for the tunnel timeout" do
    {:ok, listen_socket} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen_socket)
    on_exit(fn -> :gen_tcp.close(listen_socket) end)

    test_pid = self()

    {:ok, _acceptor} =
      Task.start_link(fn ->
        case :gen_tcp.accept(listen_socket, 2_000) do
          {:ok, socket} ->
            request = read_http_headers(socket, "")
            send(test_pid, {:proxy_request, request})
            :ok = :gen_tcp.send(socket, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
            :gen_tcp.close(socket)

          {:error, _reason} ->
            :ok
        end
      end)

    {:ok, pid} =
      start_rollbax_client(
        "token1",
        "test",
        %{},
        "https://rollbar.example.test:8443/api/1/item/",
        "http://127.0.0.1:#{port}"
      )

    on_exit(fn -> ensure_rollbax_client_down(pid) end)

    log =
      capture_log(fn ->
        body = %{"message" => %{"body" => "https-via-proxy"}}
        :ok = Client.emit(:error, System.system_time(:second), body, %{}, %{})
        assert_receive {:proxy_request, request}
        assert request =~ "CONNECT rollbar.example.test:8443 HTTP/1.1"
      end)

    assert log =~ "[error] (Rollbax) connection error: {:proxy, {:unexpected_status, 502}}"
  end

  defp read_http_headers(socket, acc) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, chunk} ->
        data = acc <> chunk

        if String.contains?(data, "\r\n\r\n") do
          data
        else
          read_http_headers(socket, data)
        end

      {:error, _reason} ->
        acc
    end
  end
end
