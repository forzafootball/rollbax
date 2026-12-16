defmodule Rollbax.LoggerTest do
  use ExUnit.RollbaxCase

  setup_all do
    {:ok, pid} = start_rollbax_client("token1", "test")

    on_exit(fn ->
      ensure_rollbax_client_down(pid)
    end)
  end

  setup context do
    assert Application.get_env(:logger, :handle_otp_reports, true) == true

    {:ok, _pid} = RollbarAPI.start(self())
    :ok = Rollbax.Logger.attach(context[:reporters])

    on_exit(fn ->
      RollbarAPI.stop()
      :ok = Rollbax.Logger.detach()
    end)
  end

  test "GenServer terminating with an Elixir error" do
    defmodule Elixir.MyGenServer do
      use GenServer

      def init(args), do: {:ok, args}

      def handle_cast(:raise_elixir, _state) do
        Map.fetch!(Map.new(), :nonexistent_key)
      end
    end

    {:ok, gen_server} = GenServer.start(MyGenServer, {})

    capture_log(fn ->
      GenServer.cast(gen_server, :raise_elixir)
    end)

    data = assert_performed_request()["data"]

    # Check the exception.
    assert data["body"]["trace"]["exception"] == %{
             "class" => "GenServer terminating (KeyError)",
             "message" => "key :nonexistent_key not found in: %{}"
           }

    assert [frame] = find_frames_for_current_file(data["body"]["trace"]["frames"])
    assert frame["method"] == "MyGenServer.handle_cast/2"

    assert data["custom"]["last_message"] =~ "$gen_cast"
    assert data["custom"]["name"] == inspect(gen_server)
    assert data["custom"]["state"] == "{}"
  after
    purge_module(MyGenServer)
  end

  test "GenServer terminating with an Erlang error" do
    defmodule Elixir.MyGenServer do
      use GenServer

      def init(args), do: {:ok, args}

      def handle_cast(:raise_erlang, state) do
        :maps.find(:a_key, [:not_a, %{}])
        {:noreply, state}
      end
    end

    {:ok, gen_server} = GenServer.start(MyGenServer, {})

    capture_log(fn ->
      GenServer.cast(gen_server, :raise_erlang)
    end)

    data = assert_performed_request()["data"]

    assert data["body"]["trace"]["exception"] == %{
             "class" => "GenServer terminating (BadMapError)",
             "message" => "expected a map, got: [:not_a, %{}]"
           }

    assert [frame] = find_frames_for_current_file(data["body"]["trace"]["frames"])
    assert frame["method"] == "MyGenServer.handle_cast/2"

    assert data["custom"]["last_message"] =~ "$gen_cast"
    assert data["custom"]["name"] == inspect(gen_server)
    assert data["custom"]["state"] == "{}"
  after
    purge_module(MyGenServer)
  end

  test "GenServer terminating because of an exit" do
    defmodule Elixir.MyGenServer do
      use GenServer

      def init(args), do: {:ok, args}

      def handle_cast(:call_self, state) do
        GenServer.call(self(), {:call, :self})
        {:noreply, state}
      end
    end

    {:ok, gen_server} = GenServer.start(MyGenServer, {})

    capture_log(fn ->
      GenServer.cast(gen_server, :call_self)
    end)

    data = assert_performed_request()["data"]

    exception = data["body"]["trace"]["exception"]
    assert exception["class"] == "GenServer terminating"
    assert exception["message"] =~ "exited in: GenServer.call(#{inspect(gen_server)}"
    assert exception["message"] =~ "process attempted to call itself"

    assert [frame] = find_frames_for_current_file(data["body"]["trace"]["frames"])
    assert frame["method"] == "MyGenServer.handle_cast/2"

    assert data["custom"]["last_message"] =~ "$gen_cast"
    assert data["custom"]["name"] == inspect(gen_server)
    assert data["custom"]["state"] == "{}"
  after
    purge_module(MyGenServer)
  end

  test "GenServer stopping" do
    defmodule Elixir.MyGenServer do
      use GenServer

      def init(args), do: {:ok, args}

      def handle_cast(:stop, state) do
        {:stop, :stop_reason, state}
      end
    end

    {:ok, gen_server} = GenServer.start(MyGenServer, {})

    capture_log(fn ->
      GenServer.cast(gen_server, :stop)
    end)

    data = assert_performed_request()["data"]

    # Check the exception.
    assert data["body"]["trace"]["exception"] == %{
             "class" => "GenServer terminating (stop)",
             "message" => ":stop_reason"
           }

    assert data["body"]["trace"]["frames"] == []

    assert data["custom"]["last_message"] =~ "$gen_cast"
    assert data["custom"]["name"] == inspect(gen_server)
    assert data["custom"]["state"] == "{}"
  after
    purge_module(MyGenServer)
  end

  test "gen_event terminating" do
    defmodule Elixir.MyGenEventHandler do
      @behaviour :gen_event

      def init(state), do: {:ok, state}
      def terminate(_reason, _state), do: :ok
      def code_change(_old_vsn, state, _extra), do: {:ok, state}
      def handle_call(_request, state), do: {:ok, :ok, state}
      def handle_info(_message, state), do: {:ok, state}

      def handle_event(:raise_error, state) do
        raise "oops"
        {:ok, state}
      end
    end

    {:ok, manager} = :gen_event.start()

    on_exit(fn -> refute Process.alive?(manager) end)

    on_exit(fn ->
      if Process.alive?(manager) do
        :gen_event.stop(manager)
      end
    end)

    :ok = :gen_event.add_handler(manager, MyGenEventHandler, {})

    capture_log(fn ->
      :gen_event.notify(manager, :raise_error)

      data = assert_performed_request()["data"]

      # Check the exception.
      assert data["body"]["trace"]["exception"] == %{
               "class" => "gen_event handler terminating (RuntimeError)",
               "message" => "oops"
             }

      assert [frame] = find_frames_for_current_file(data["body"]["trace"]["frames"])
      assert frame["method"] == "MyGenEventHandler.handle_event/2"

      assert data["custom"] == %{
               "name" => "MyGenEventHandler",
               "manager" => inspect(manager),
               "last_message" => ":raise_error",
               "state" => "{}"
             }
    end)
  after
    purge_module(MyGenEventHandler)
  end

  test "process raising an error" do
    capture_log(fn ->
      pid = spawn(fn -> raise "oops" end)

      data = assert_performed_request()["data"]

      assert data["body"]["trace"]["exception"] == %{
               "class" => "error in process (RuntimeError)",
               "message" => "oops"
             }

      assert [frame] = find_frames_for_current_file(data["body"]["trace"]["frames"])

      assert frame["method"] =~
               ~r[anonymous fn/0 in Rollbax.LoggerTest.(\")?test process raising an error(\")?/1]

      assert data["custom"] == %{"pid" => inspect(pid)}
    end)
  end

  test "task with anonymous function raising an error" do
    capture_log(fn ->
      {:ok, task} = Task.start(fn -> raise "oops" end)

      data = assert_performed_request()["data"]

      assert data["body"]["trace"]["exception"] == %{
               "class" => "Task terminating (RuntimeError)",
               "message" => "oops"
             }

      assert [frame] = find_frames_for_current_file(data["body"]["trace"]["frames"])

      assert frame["method"] =~
               ~r[anonymous fn/0 in Rollbax.LoggerTest.(\")?test task with anonymous function raising an error(\")?/1]

      assert data["custom"]["name"] == inspect(task)
      assert data["custom"]["function"] =~ ~r/\A#Function<.* in Rollbax\.LoggerTest/
      assert data["custom"]["arguments"] == "[]"
    end)
  end

  test "task with mfa raising an error" do
    defmodule Elixir.MyModule do
      def raise_error(message), do: raise(message)
    end

    capture_log(fn ->
      {:ok, task} = Task.start(MyModule, :raise_error, ["my message"])

      data = assert_performed_request()["data"]

      assert data["body"]["trace"]["exception"] == %{
               "class" => "Task terminating (RuntimeError)",
               "message" => "my message"
             }

      assert [frame] = find_frames_for_current_file(data["body"]["trace"]["frames"])
      assert frame["method"] == "MyModule.raise_error/1"

      assert data["custom"] == %{
               "name" => inspect(task),
               "function" => "&MyModule.raise_error/1",
               "arguments" => ~s(["my message"]),
               "started_from" => inspect(self())
             }
    end)
  after
    purge_module(MyModule)
  end

  if List.to_integer(:erlang.system_info(:otp_release)) < 19 do
    test "gen_fsm terminating" do
      defmodule Elixir.MyGenFsm do
        @behaviour :gen_fsm
        def init(data), do: {:ok, :idle, data}
        def terminate(_reason, _state, _data), do: :ok
        def code_change(_vsn, state, data, _extra), do: {:ok, state, data}
        def handle_event(_event, state, data), do: {:next_state, state, data}
        def handle_sync_event(_event, _from, state, data), do: {:next_state, state, data}
        def handle_info(_message, state, data), do: {:next_state, state, data}

        def idle(:error, state) do
          :maps.find(:a_key, _not_a_map = [])
          {:next_state, :idle, state}
        end
      end

      capture_log(fn ->
        {:ok, gen_fsm} = :gen_fsm.start(MyGenFsm, {}, _opts = [])

        :gen_fsm.send_event(gen_fsm, :error)

        data = assert_performed_request()["data"]

        # Check the exception.
        assert data["body"]["trace"]["exception"] == %{
                 "class" => "State machine terminating (BadMapError)",
                 "message" => "expected a map, got: []"
               }

        assert [frame] = find_frames_for_current_file(data["body"]["trace"]["frames"])
        assert frame["method"] == "MyGenFsm.idle/2"

        assert data["custom"] == %{
                 "last_event" => ":error",
                 "name" => inspect(gen_fsm),
                 "state" => ":idle",
                 "data" => "{}"
               }
      end)
    after
      purge_module(MyGenFsm)
    end
  end

  test "when the endpoint is down, no logs are reported" do
    :ok = RollbarAPI.stop()

    capture_log(fn ->
      spawn(fn -> raise "oops" end)
      refute_receive {:api_request, _body}
    end)
  end

  @tag reporters: [Rollbax.Reporter.Silencing]
  test "reporters can skip events" do
    capture_log(fn ->
      spawn(fn -> raise "oops" end)
      refute_receive {:api_request, _body}
    end)
  end

  test "ignores events with rollbax: false metadata" do
    defmodule Elixir.SuppressedGenServer do
      use GenServer

      def init(args) do
        Logger.metadata(rollbax: false)
        {:ok, args}
      end

      def handle_cast(:boom, _state) do
        raise "suppressed gs"
      end
    end

    {:ok, gen_server} = GenServer.start(SuppressedGenServer, {})
    stacktrace = [{__MODULE__, :sample, 0, [file: ~c"sample.exs", line: 1]}]

    capture_log(fn ->
      GenServer.cast(gen_server, :boom)

      :logger.error(
        ~c"Error in process ~p with exit value:~n~p~n",
        [self(), {RuntimeError.exception("suppressed direct"), stacktrace}],
        %{rollbax: false}
      )

      refute_receive {:api_request, _body}
    end)

    capture_log(fn ->
      :logger.error(
        ~c"Error in process ~p with exit value:~n~p~n",
        [self(), {RuntimeError.exception("not suppressed"), stacktrace}]
      )

      data = assert_performed_request()["data"]
      assert data["body"]["trace"]["exception"]["message"] == "not suppressed"
    end)
  after
    purge_module(SuppressedGenServer)
  end

  test "ignores events whose group leader is on a remote node" do
    # ETF NEW_PID_EXT (tag 88) for a synthetic pid on a remote node.
    <<131, node_ext::binary>> = :erlang.term_to_binary(:remote@host)
    remote_pid = :erlang.binary_to_term(<<131, 88, node_ext::binary, 1::32, 0::32, 1::32>>)

    assert is_pid(remote_pid)
    assert node(remote_pid) == :remote@host
    assert node(remote_pid) != node()

    stacktrace = [{__MODULE__, :sample, 0, [file: ~c"sample.exs", line: 1]}]

    capture_log(fn ->
      :logger.error(
        ~c"Error in process ~p with exit value:~n~p~n",
        [self(), {RuntimeError.exception("remote crash"), stacktrace}],
        %{gl: remote_pid}
      )

      refute_receive {:api_request, _body}
    end)
  end

  test "custom reporter can match and ignore a Task crash and fall through on :next" do
    defmodule Elixir.MyTaskModule do
      def run(message), do: raise(message)
    end

    defmodule Elixir.CustomTaskReporter do
      @behaviour Rollbax.Reporter

      def handle_event(
            :error,
            {outer_pid, ~c"** Task " ++ _,
             [
               name,
               starter,
               function,
               arguments,
               {%RuntimeError{message: "ignored blip"}, _stacktrace}
             ]}
          ) do
        send(starter, {:ignored_task, outer_pid, name, starter, function, arguments})
        :ignore
      end

      def handle_event(_type, _event), do: :next
    end

    :ok = Rollbax.Logger.attach([CustomTaskReporter, Rollbax.Reporter.Standard])

    caller = self()

    capture_log(fn ->
      {:ok, ignored_task} = Task.start(MyTaskModule, :run, ["ignored blip"])

      assert_receive {:ignored_task, ^ignored_task, ^ignored_task, ^caller, fun, ["ignored blip"]}
      assert fun == (&MyTaskModule.run/1)
      refute_receive {:ignored_task, _, _, _, _, _}
      refute_receive {:api_request, _body}

      {:ok, reported_task} = Task.start(MyTaskModule, :run, ["reported error"])
      data = assert_performed_request()["data"]

      assert data["body"]["trace"]["exception"] == %{
               "class" => "Task terminating (RuntimeError)",
               "message" => "reported error"
             }

      assert data["custom"]["name"] == inspect(reported_task)
      assert data["custom"]["started_from"] == inspect(caller)
      refute_receive {:api_request, _body}
    end)
  after
    purge_module(MyTaskModule)
    purge_module(CustomTaskReporter)
  end

  test "forwards meta[:pid] as the outer event pid when it differs from the crash pid" do
    defmodule Elixir.OuterPidReporter do
      @behaviour Rollbax.Reporter

      def handle_event(
            :error,
            {outer_pid, ~c"Error in process " ++ _,
             [crash_pid, {%RuntimeError{message: "outer pid check"}, _stacktrace}]}
          ) do
        send(crash_pid, {:outer_pid_check, outer_pid, crash_pid})
        :next
      end

      def handle_event(_type, _event), do: :next
    end

    :ok = Rollbax.Logger.attach([OuterPidReporter, Rollbax.Reporter.Standard])

    caller = self()
    meta_pid = spawn(fn -> :ok end)
    assert meta_pid != caller
    stacktrace = [{__MODULE__, :sample, 0, [file: ~c"sample.exs", line: 1]}]

    capture_log(fn ->
      :logger.error(
        ~c"Error in process ~p with exit value:~n~p~n",
        [caller, {RuntimeError.exception("outer pid check"), stacktrace}],
        %{pid: meta_pid}
      )

      assert_receive {:outer_pid_check, ^meta_pid, ^caller}

      data = assert_performed_request()["data"]
      assert data["custom"]["pid"] == inspect(caller)
    end)
  after
    purge_module(OuterPidReporter)
  end

  test "primary filter returns :ignore and preserves event metadata for downstream handlers" do
    defmodule Elixir.NextPassReporter do
      @behaviour Rollbax.Reporter

      def handle_event(
            :error,
            {_outer_pid, ~c"Error in process " ++ _,
             [crash_pid, {%RuntimeError{message: "meta check"}, _stacktrace}]}
          ) do
        send(crash_pid, {:next_pass_reporter, crash_pid})
        :next
      end

      def handle_event(_type, _event), do: :next
    end

    handler_id = :rollbax_logger_test_meta_probe
    :ok = Rollbax.Logger.attach([NextPassReporter, Rollbax.Reporter.Standard])

    :ok =
      :logger.add_handler(handler_id, Rollbax.LoggerTest.ProbeLoggerHandler, %{config: self()})

    on_exit(fn -> :logger.remove_handler(handler_id) end)

    caller = self()
    meta_pid = spawn(fn -> :ok end)
    assert meta_pid != caller
    stacktrace = [{__MODULE__, :sample, 0, [file: ~c"sample.exs", line: 1]}]
    original_meta = %{probe: true, custom_key: :preserved, pid: meta_pid}

    assert :ignore ==
             Rollbax.Logger.filter(
               %{
                 level: :error,
                 msg:
                   {~c"Error in process ~p with exit value:~n~p~n",
                    [caller, {RuntimeError.exception("filter check"), stacktrace}]},
                 meta: original_meta
               },
               %{reporters: [Rollbax.Reporter.Silencing]}
             )

    capture_log(fn ->
      :logger.error(
        ~c"Error in process ~p with exit value:~n~p~n",
        [caller, {RuntimeError.exception("meta check"), stacktrace}],
        original_meta
      )

      assert_receive {:next_pass_reporter, ^caller}
      assert_receive {:logger_event, %{meta: %{probe: true} = downstream_meta}}
      assert downstream_meta[:custom_key] == :preserved
      assert downstream_meta[:pid] == meta_pid
      refute Map.has_key?(downstream_meta, :rollbax)
      assert_performed_request()
      refute_receive {:next_pass_reporter, _}
      refute_receive {:api_request, _body}
    end)
  after
    purge_module(NextPassReporter)
  end

  test "GenServer terminating in handle_call reports once with client_info present" do
    defmodule Elixir.MyCallGenServer do
      use GenServer

      def init(args), do: {:ok, args}

      def handle_call(:boom, _from, _state) do
        raise "call boom"
      end
    end

    defmodule Elixir.CallRecordingReporter do
      @behaviour Rollbax.Reporter

      def handle_event(type, event) do
        send(:handle_call_reporter_test, {:reporter_event, type, event})
        :next
      end
    end

    Process.register(self(), :handle_call_reporter_test)
    :ok = Rollbax.Logger.attach([CallRecordingReporter, Rollbax.Reporter.Standard])

    {:ok, gen_server} = GenServer.start(MyCallGenServer, {})

    capture_log(fn ->
      try do
        GenServer.call(gen_server, :boom)
      catch
        :exit, _ -> :ok
      end

      assert_receive {:reporter_event, :error, {^gen_server, ~c"** Generic server ", _data}}
      refute_receive {:reporter_event, _, _}

      data = assert_performed_request()["data"]

      assert data["body"]["trace"]["exception"] == %{
               "class" => "GenServer terminating (RuntimeError)",
               "message" => "call boom"
             }

      assert [frame] = find_frames_for_current_file(data["body"]["trace"]["frames"])
      assert frame["method"] == "MyCallGenServer.handle_call/3"

      assert data["custom"]["last_message"] == ":boom"
      assert data["custom"]["name"] == inspect(gen_server)
      assert data["custom"]["state"] == "{}"

      refute_receive {:api_request, _body}
    end)
  after
    if Process.whereis(:handle_call_reporter_test) == self() do
      Process.unregister(:handle_call_reporter_test)
    end

    purge_module(MyCallGenServer)
    purge_module(CallRecordingReporter)
  end

  test "gen_event terminating with non-EXIT bad return value" do
    defmodule Elixir.MyBadReturnGenEventHandler do
      @behaviour :gen_event

      def init(state), do: {:ok, state}
      def terminate(_reason, _state), do: :ok
      def code_change(_old_vsn, state, _extra), do: {:ok, state}
      def handle_call(_request, state), do: {:ok, :ok, state}
      def handle_info(_message, state), do: {:ok, state}

      def handle_event(:bad_return, _state) do
        :unexpected_return
      end
    end

    {:ok, manager} = :gen_event.start()

    on_exit(fn -> refute Process.alive?(manager) end)

    on_exit(fn ->
      if Process.alive?(manager) do
        :gen_event.stop(manager)
      end
    end)

    :ok = :gen_event.add_handler(manager, MyBadReturnGenEventHandler, {})

    capture_log(fn ->
      :gen_event.notify(manager, :bad_return)

      data = assert_performed_request()["data"]

      assert data["body"]["trace"]["exception"] == %{
               "class" => "gen_event handler terminating (stop)",
               "message" => ":unexpected_return"
             }

      assert data["body"]["trace"]["frames"] == []

      assert data["custom"] == %{
               "name" => "MyBadReturnGenEventHandler",
               "manager" => inspect(manager),
               "last_message" => ":bad_return",
               "state" => "{}"
             }
    end)
  after
    purge_module(MyBadReturnGenEventHandler)
  end

  test "distributed 3-element Error in process event" do
    pid = self()
    stacktrace = [{__MODULE__, :sample, 0, [file: ~c"sample.exs", line: 1]}]

    capture_log(fn ->
      :logger.error(
        ~c"Error in process ~p on node ~p with exit value:~n~p~n",
        [pid, node(), {RuntimeError.exception("distributed boom"), stacktrace}]
      )

      data = assert_performed_request()["data"]

      assert data["body"]["trace"]["exception"] == %{
               "class" => "error in process (RuntimeError)",
               "message" => "distributed boom"
             }

      assert data["custom"] == %{"pid" => inspect(pid)}
    end)
  end

  test "translates :error_logger.error_msg reports" do
    defmodule Elixir.RecordingErrorMsgReporter do
      @behaviour Rollbax.Reporter

      def handle_event(:error, {outer_pid, format, [target_pid | _] = args})
          when is_pid(target_pid) do
        send(target_pid, {:error_msg_event, outer_pid, format, args})
        :next
      end

      def handle_event(_type, _event), do: :next
    end

    :ok = Rollbax.Logger.attach([RecordingErrorMsgReporter, Rollbax.Reporter.Standard])

    pid = self()
    current_node = node()
    stacktrace = [{__MODULE__, :sample, 0, [file: ~c"sample.exs", line: 1]}]
    reason = {RuntimeError.exception("error_logger boom"), stacktrace}
    two_arg_format = ~c"Error in process ~p with exit value:~n~p~n"
    three_arg_format = ~c"Error in process ~p on node ~p with exit value:~n~p~n"

    capture_log(fn ->
      :error_logger.error_msg(two_arg_format, [pid, reason])

      assert_receive {:error_msg_event, ^pid, ^two_arg_format, [^pid, ^reason]}

      data = assert_performed_request()["data"]

      assert data["body"]["trace"]["exception"] == %{
               "class" => "error in process (RuntimeError)",
               "message" => "error_logger boom"
             }

      assert data["custom"] == %{"pid" => inspect(pid)}

      :error_logger.error_msg(three_arg_format, [pid, current_node, reason])

      assert_receive {:error_msg_event, ^pid, ^three_arg_format, [^pid, ^current_node, ^reason]}
      refute_receive {:error_msg_event, _, _, _}
      refute_receive {:api_request, _body}
    end)
  after
    purge_module(RecordingErrorMsgReporter)
  end

  test "failing custom reporter logs with rollbax: false and does not evict the primary filter" do
    defmodule Elixir.FailingReporter do
      @behaviour Rollbax.Reporter

      def handle_event(
            :error,
            {_pid, ~c"Error in process " ++ _,
             [_crash_pid, {%RuntimeError{message: "trigger reporter raise"}, _stacktrace}]}
          ) do
        raise "reporter exploded"
      end

      def handle_event(
            :error,
            {_pid, ~c"Error in process " ++ _,
             [_crash_pid, {%RuntimeError{message: "trigger reporter throw"}, _stacktrace}]}
          ) do
        throw(:reporter_thrown)
      end

      def handle_event(_type, _event), do: :next
    end

    handler_id = :rollbax_logger_test_failing_reporter_probe
    :ok = Rollbax.Logger.attach([FailingReporter, Rollbax.Reporter.Standard])

    :ok =
      :logger.add_handler(handler_id, Rollbax.LoggerTest.ProbeLoggerHandler, %{config: self()})

    on_exit(fn -> :logger.remove_handler(handler_id) end)

    raise_log =
      capture_log(fn ->
        spawn(fn -> raise "trigger reporter raise" end)
        refute_receive {:api_request, _body}
      end)

    assert raise_log =~ "(Rollbax) reporter failed:"
    assert raise_log =~ "reporter exploded"

    assert_receive {:logger_event,
                    %{level: :error, meta: %{rollbax: false}, msg: {:string, raise_msg}}}

    assert IO.iodata_to_binary(raise_msg) =~ "reporter exploded"
    assert primary_filter_count() == 1

    throw_log =
      capture_log(fn ->
        spawn(fn -> raise "trigger reporter throw" end)
        refute_receive {:api_request, _body}
      end)

    assert throw_log =~ "(Rollbax) reporter failed:"
    assert throw_log =~ ":reporter_thrown"

    assert_receive {:logger_event,
                    %{level: :error, meta: %{rollbax: false}, msg: {:string, throw_msg}}}

    assert IO.iodata_to_binary(throw_msg) =~ ":reporter_thrown"
    assert primary_filter_count() == 1

    capture_log(fn ->
      spawn(fn -> raise "still reporting" end)

      data = assert_performed_request()["data"]
      assert data["body"]["trace"]["exception"]["message"] == "still reporting"
    end)
  after
    purge_module(FailingReporter)
  end

  defp find_frames_for_current_file(frames) do
    current_file = Path.relative_to_cwd(__ENV__.file)
    Enum.filter(frames, &(&1["filename"] == current_file))
  end
end

defmodule Rollbax.LoggerTest.ProbeLoggerHandler do
  def log(event, %{config: test_pid}) do
    send(test_pid, {:logger_event, event})
    :ok
  end
end
