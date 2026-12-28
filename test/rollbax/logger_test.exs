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
      # Detached first: the server's own shutdown must not be reported to the next test.
      :ok = Rollbax.Logger.detach()
      RollbarAPI.stop()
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
             "message" => "KeyError (message omitted)"
           }

    assert [frame] = find_frames_for_current_file(data["body"]["trace"]["frames"])
    assert frame["method"] == "MyGenServer.handle_cast/2"

    assert data["custom"] == %{"name" => inspect(gen_server)}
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
             "message" => "BadMapError (message omitted)"
           }

    assert [frame] = find_frames_for_current_file(data["body"]["trace"]["frames"])
    assert frame["method"] == "MyGenServer.handle_cast/2"

    assert data["custom"] == %{"name" => inspect(gen_server)}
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

    assert exception["message"] ==
             "exited in: GenServer.call/3 to #{inspect(gen_server)}\n    ** (EXIT) :calling_self"

    assert [frame] = find_frames_for_current_file(data["body"]["trace"]["frames"])
    assert frame["method"] == "MyGenServer.handle_cast/2"

    assert data["custom"] == %{"name" => inspect(gen_server)}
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

    assert data["custom"] == %{"name" => inspect(gen_server)}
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
               "manager" => inspect(manager)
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
      refute Map.has_key?(data["custom"], "arguments")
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
               "started_from" => inspect(self())
             }
    end)
  after
    purge_module(MyModule)
  end

  describe "contents of a crashed process" do
    @marker "marker-5f0c"

    defmodule MarkedGenServer do
      use GenServer

      def start_link(state), do: GenServer.start_link(__MODULE__, state)
      def init(state), do: {:ok, state}

      def handle_call({:stuck, _marker}, _from, state), do: {:noreply, state}

      def handle_cast({:raise, _marker}, _state), do: raise("oops")
      def handle_cast({:bad_return, _marker}, state), do: {:unexpected, state}
      def handle_cast({:match, _marker}, state), do: {:ok, _} = state

      def handle_cast({:call, server, marker}, _state) do
        GenServer.call(server, {:unhandled, marker})
      end

      def handle_cast({:timeout, server, marker}, state) do
        GenServer.call(server, {:stuck, marker}, 1)
        {:noreply, state}
      end

      def handle_info({:known, _marker}, state), do: {:noreply, state}
    end

    defmodule MarkedTask do
      def run(_marker), do: raise("oops")
      def only_atoms(argument) when is_atom(argument), do: argument
    end

    test "leaves out the state and the last message of a GenServer" do
      {gen_server, data} = crash_gen_server(&GenServer.cast(&1, {:raise, @marker}))

      assert data["body"]["trace"]["exception"] == %{
               "class" => "GenServer terminating (RuntimeError)",
               "message" => "oops"
             }

      assert [frame | _] = data["body"]["trace"]["frames"]
      assert frame["method"] == "Rollbax.LoggerTest.MarkedGenServer.handle_cast/2"
      assert data["custom"] == %{"name" => inspect(gen_server)}
    end

    test "leaves out the arguments of a function clause error" do
      {_gen_server, data} = crash_gen_server(&send(&1, {:unknown, @marker}))
      function = "Rollbax.LoggerTest.MarkedGenServer.handle_info/2"

      assert data["body"]["trace"]["exception"] == %{
               "class" => "GenServer terminating (FunctionClauseError)",
               "message" => "no function clause matching in " <> function
             }

      assert [frame | _] = data["body"]["trace"]["frames"]
      assert frame["method"] == function
      refute Map.has_key?(frame, "args")
    end

    test "leaves out a bad return value" do
      {_gen_server, data} = crash_gen_server(&GenServer.cast(&1, {:bad_return, @marker}))

      assert data["body"]["trace"]["exception"] == %{
               "class" => "GenServer terminating (stop)",
               "message" => "{:bad_return_value, ...}"
             }
    end

    test "leaves out the term of a match error" do
      {_gen_server, data} = crash_gen_server(&GenServer.cast(&1, {:match, @marker}))

      assert data["body"]["trace"]["exception"] == %{
               "class" => "GenServer terminating (MatchError)",
               "message" => "MatchError (message omitted)"
             }
    end

    test "leaves out the arguments of a call that failed because the server crashed" do
      # Not reported itself, so that the only report is the caller's.
      {:ok, server} =
        Agent.start(fn -> Logger.metadata(rollbax: false) end)

      :sys.replace_state(server, fn _state -> @marker end)
      {_gen_server, data} = crash_gen_server(&GenServer.cast(&1, {:call, server, @marker}))

      assert data["body"]["trace"]["exception"]["message"] ==
               "exited in: GenServer.call/3 to #{inspect(server)}\n    ** (EXIT) " <>
                 "(FunctionClauseError) no function clause matching in Agent.Server.handle_call/3"
    end

    test "leaves out the arguments of a call that timed out" do
      server = start_supervised!({MarkedGenServer, @marker})

      {_gen_server, data} =
        crash_gen_server(&GenServer.cast(&1, {:timeout, server, @marker}))

      assert data["body"]["trace"]["exception"]["message"] ==
               "exited in: GenServer.call/3 to #{inspect(server)}\n    ** (EXIT) :timeout"
    end

    test "leaves out the arguments of a task" do
      for {function, message} <- [
            {:run, "oops"},
            {:only_atoms,
             "no function clause matching in Rollbax.LoggerTest.MarkedTask.only_atoms/1"}
          ] do
        capture_log(fn ->
          {:ok, task} = Task.start(MarkedTask, function, [@marker])
          data = assert_unmarked_request()

          assert data["body"]["trace"]["exception"]["message"] == message
          assert [%{"method" => method} = frame | _] = data["body"]["trace"]["frames"]
          assert method == "Rollbax.LoggerTest.MarkedTask.#{function}/1"
          assert frame["filename"] == Path.relative_to_cwd(__ENV__.file)

          assert data["custom"] == %{
                   "name" => inspect(task),
                   "function" => "&Rollbax.LoggerTest.MarkedTask.#{function}/1",
                   "started_from" => inspect(self())
                 }
        end)
      end
    end

    test "leaves out the arguments and the thrown term of a plain process" do
      for {fun, class, message} <- [
            {fn -> MarkedTask.only_atoms(@marker) end, "FunctionClauseError",
             "no function clause matching in Rollbax.LoggerTest.MarkedTask.only_atoms/1"},
            {fn -> throw(@marker) end, "ErlangError", "{:nocatch, ...}"}
          ] do
        capture_log(fn ->
          spawn(fun)
          data = assert_unmarked_request()

          assert data["body"]["trace"]["exception"] == %{
                   "class" => "error in process (#{class})",
                   "message" => message
                 }
        end)
      end
    end

    test "leaves out what an exception's own message can print" do
      stacktrace = [{MarkedTask, :only_atoms, [@marker], []}]
      {clause, _stacktrace} = Exception.blame(:error, :function_clause, stacktrace)
      plus = [{:erlang, :+, [@marker, 2], []}]
      {arithmetic, _stacktrace} = Exception.blame(:error, :badarith, plus)
      assert Exception.message(clause) =~ @marker
      assert Exception.message(arithmetic) =~ @marker

      undefined = %UndefinedFunctionError{module: M, function: :f, arity: 1, reason: @marker}

      for {exception, message} <- [
            {clause, "no function clause matching in Rollbax.LoggerTest.MarkedTask.only_atoms/1"},
            {arithmetic, "ArithmeticError (message omitted)"},
            {%SystemLimitError{message: @marker}, "SystemLimitError (message omitted)"},
            {%ArgumentError{message: @marker}, "ArgumentError (message omitted)"},
            {undefined, "function M.f/1 is undefined"}
          ] do
        assert item([MarkedTask, @marker, @marker, {exception, stacktrace}])["message"] == message
      end
    end

    test "doesn't take a returned or thrown term for a stacktrace or a call" do
      frames = [{Foo, :run, 1, [file: String.to_charlist(@marker), line: 1]}]
      call = {GenServer, :run, [String.to_atom(@marker)]}

      for tag <- [:bad_return_value, :nocatch, :shutdown], data <- [frames, call] do
        item = item([MarkedTask, @marker, @marker, {tag, data}])
        assert item["class"] == "GenServer terminating (stop)"
        assert item["message"] == "{#{inspect(tag)}, ...}"
        assert item["frames"] == []
      end
    end

    test "leaves out the terms of a registered name" do
      registry = start_supervised!({Registry, keys: :unique, name: MarkedRegistry})
      assert is_pid(registry)
      name = {:via, Registry, {MarkedRegistry, @marker, @marker}}
      {:ok, gen_server} = GenServer.start(MarkedGenServer, nil, name: name)

      capture_log(fn ->
        GenServer.cast(gen_server, {:raise, @marker})
        assert assert_unmarked_request()["custom"] == %{"name" => "{MarkedRegistry, ...}"}
      end)

      event = [{MarkedTask, @marker}, self(), @marker, @marker, :oops]
      custom = item(event, ~c"** gen_event handler ")["custom"]

      assert custom == %{
               "name" => "{Rollbax.LoggerTest.MarkedTask, ...}",
               "manager" => inspect(self())
             }
    end

    test "leaves out the event, the state and the data of a state machine" do
      stacktrace = [{MarkedTask, :only_atoms, [@marker], [file: ~c"a.ex", line: 3]}]
      data = [MarkedTask, @marker, @marker, @marker, {:function_clause, stacktrace}]
      item = item(data, ~c"** State machine ~p terminating")

      assert item["class"] == "State machine terminating (FunctionClauseError)"
      assert item["custom"] == %{"name" => "Rollbax.LoggerTest.MarkedTask"}

      assert item["frames"] == [
               %{
                 "method" => "Rollbax.LoggerTest.MarkedTask.only_atoms/1",
                 "filename" => "a.ex",
                 "lineno" => 3
               }
             ]
    end

    test "still reports a crash with a term that can't be shown" do
      good = {MarkedTask, :run, 1, [file: ~c"a.ex", line: 3]}
      frame = %{"method" => "Rollbax.LoggerTest.MarkedTask.run/1"}
      located = Map.merge(frame, %{"filename" => "a.ex", "lineno" => 3})

      for {entry, frames} <- [
            {{%URI{host: @marker}, :host, [], []}, [located]},
            {{MarkedTask, :run, [@marker | :improper], []}, [located]},
            {{MarkedTask, :run, 1, [{:line, 5} | :improper]}, [located]},
            {{MarkedTask, :run, 1, [file: @marker, line: @marker]}, [frame, located]},
            {{MarkedTask, :run, 1, [error_info: %{module: MarkedTask, cause: @marker}]},
             [frame, located]}
          ],
          {format, prefix} <- [
            {~c"** Generic server ", [MarkedTask, @marker, @marker]},
            {~c"Error in process ", [self()]}
          ] do
        assert item(prefix ++ [{:badarg, [entry, good]}], format)["frames"] == frames
      end

      invalid = {%RuntimeError{message: "a" <> <<255>>}, [good]}
      assert item([MarkedTask, @marker, @marker, invalid])["message"] == "a\uFFFD"
    end

    test "describes any other reason by its shape" do
      for {reason, message} <- [
            {:normal_atom, ":normal_atom"},
            {{:shutdown, @marker}, "{:shutdown, ...}"},
            {{:failed, [@marker]}, "{:failed, ...}"},
            {{@marker, :failed}, "(omitted)"},
            {@marker, "(omitted)"},
            {[@marker], "(omitted)"},
            {%{key: @marker}, "(omitted)"},
            {%URI{userinfo: @marker}, "%URI{...}"},
            {%KeyError{key: @marker, term: %{}}, "(KeyError) KeyError (message omitted)"},
            {{:noproc, {MarkedTask, :run, [@marker | :improper]}}, "{:noproc, ...}"},
            {{:noproc, {MarkedTask, :run, [:some_atom, @marker]}},
             "exited in: Rollbax.LoggerTest.MarkedTask.run/2\n    ** (EXIT) :noproc"}
          ] do
        assert item([MarkedTask, @marker, @marker, reason])["message"] == message
      end
    end

    test "can be reported by a reporter that builds on the standard one" do
      defmodule Elixir.StateReporter do
        @behaviour Rollbax.Reporter

        def handle_event(
              :error,
              {_pid, ~c"** Generic server " ++ _, [_name, _last_message, state, _reason]} = event
            ) do
          exception = Rollbax.Reporter.Standard.handle_event(:error, event)
          put_in(exception.custom["state"], inspect(state))
        end

        def handle_event(_type, _event), do: :next
      end

      :ok = Rollbax.Logger.attach([StateReporter, Rollbax.Reporter.Standard])
      {:ok, gen_server} = GenServer.start(MarkedGenServer, @marker)

      capture_log(fn ->
        GenServer.cast(gen_server, {:raise, @marker})
        data = assert_performed_request()["data"]
        assert data["custom"] == %{"name" => inspect(gen_server), "state" => inspect(@marker)}
      end)
    after
      purge_module(StateReporter)
    end

    defp crash_gen_server(crash) do
      {:ok, gen_server} = GenServer.start(MarkedGenServer, @marker)
      test = self()

      capture_log(fn ->
        crash.(gen_server)
        send(test, {:reported, assert_unmarked_request()})
      end)

      assert_received {:reported, data}
      {gen_server, data}
    end

    defp assert_unmarked_request() do
      assert_receive {:api_request, body}, 1_000
      refute body =~ @marker
      Jason.decode!(body)["data"]
    end

    # The parts of the item that Rollbax would send, checked as JSON.
    defp item(data, format \\ ~c"** Generic server ") do
      exception = Rollbax.Reporter.Standard.handle_event(:error, {self(), format, data})
      %Rollbax.Exception{class: class, message: message, stacktrace: stacktrace} = exception
      body = Rollbax.Item.exception_body(class, message, stacktrace)

      json = Jason.encode!(%{"body" => body, "custom" => exception.custom})
      refute json =~ @marker
      refute json =~ ~s("args")

      %{"body" => %{"trace" => trace}, "custom" => custom} = Jason.decode!(json)
      trace["exception"] |> Map.put("frames", trace["frames"]) |> Map.put("custom", custom)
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

      assert data["custom"] == %{"name" => inspect(gen_server)}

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
               "manager" => inspect(manager)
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
