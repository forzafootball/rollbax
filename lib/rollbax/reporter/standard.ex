defmodule Rollbax.Reporter.Standard do
  @moduledoc """
  A `Rollbax.Reporter` that translates crashes and exits from processes to nicely-formatted
  Rollbar exceptions.

  A process can hold credentials or personal data, so its contents are not reported. Each report
  says what crashed and where:

    * the pid of the process or the atom it is registered with (and the same for the `:gen_event`
      manager and the starter of a task); any other name is described by its shape
    * the function that a task was running, by name and arity
    * the type of the exception, and the stacktrace with arities in place of arguments
    * a message made of names and text, as described below

  The state, data, last message, last event and arguments of the process are left out.

  ## Messages

  Many errors print the term that caused them, and an exit prints the arguments of the call that
  failed. Only a `RuntimeError` is reported with its own message, so don't interpolate private data
  into it. Any other exception is reported by its type, and by its function if a function clause
  didn't match or a function is undefined.

  Any other reason is reported by its shape: `{:bad_return_value, state}` becomes
  `{:bad_return_value, ...}`. An atom is reported as it is, also as the first element of a tuple.

  Elixir's `Logger` still logs the crash as usual.

  ## Reporting more

  To send more than this, put a reporter of your own before this one in the `:reporters`
  configuration (see `Rollbax.Logger`). It receives the event as OTP reported it, and it can build
  on this reporter. For example, to add the state of a GenServer:

      defmodule MyApp.StateReporter do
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

      config :rollbax, reporters: [MyApp.StateReporter, Rollbax.Reporter.Standard]

  """

  @behaviour Rollbax.Reporter

  @data_tags [:bad_return_value, :nocatch, :shutdown, :bad_call, :bad_cast]

  def handle_event(:error, {_pid, format, data}) do
    handle_error_format(format, data)
  end

  def handle_event(_type, _event) do
    :next
  end

  # Errors in a GenServer.
  defp handle_error_format(~c"** Generic server " ++ _, [name, _last_message, _state, reason]) do
    {class, message, stacktrace} = format_as_exception(reason, "GenServer terminating")

    %Rollbax.Exception{
      class: class,
      message: message,
      stacktrace: stacktrace,
      custom: %{
        "name" => describe_process(name)
      }
    }
  end

  # Errors in a GenEvent handler.
  defp handle_error_format(~c"** gen_event handler " ++ _, [
         name,
         manager,
         _last_message,
         _state,
         reason
       ]) do
    {class, message, stacktrace} = format_as_exception(reason, "gen_event handler terminating")

    %Rollbax.Exception{
      class: class,
      message: message,
      stacktrace: stacktrace,
      custom: %{
        "name" => describe_process(name),
        "manager" => describe_process(manager)
      }
    }
  end

  # Errors in a task.
  defp handle_error_format(~c"** Task " ++ _, [name, starter, function, _arguments, reason]) do
    {class, message, stacktrace} = format_as_exception(reason, "Task terminating")

    %Rollbax.Exception{
      class: class,
      message: message,
      stacktrace: stacktrace,
      custom: %{
        "name" => describe_process(name),
        "started_from" => describe_process(starter),
        "function" => describe_function(function)
      }
    }
  end

  defp handle_error_format(~c"** State machine " ++ _ = message, data) do
    if charlist_contains?(message, ~c"Callback mode") do
      :next
    else
      handle_gen_fsm_error(data)
    end
  end

  # Errors in a regular process.
  defp handle_error_format(~c"Error in process " ++ _, [pid, {reason, stacktrace}]) do
    stacktrace = frames(stacktrace)
    exception = normalize(reason, stacktrace)

    %Rollbax.Exception{
      class: "error in process (#{inspect(exception.__struct__)})",
      message: exception_message(exception),
      stacktrace: stacktrace,
      custom: %{
        "pid" => describe_process(pid)
      }
    }
  end

  # Any other error (for example, the ones logged through
  # :error_logger.error_msg/1). This reporter doesn't report those to Rollbar.
  defp handle_error_format(_format, _data) do
    :next
  end

  defp handle_gen_fsm_error([name, _last_event, _state, _data, reason]) do
    {class, message, stacktrace} = format_as_exception(reason, "State machine terminating")

    %Rollbax.Exception{
      class: class,
      message: message,
      stacktrace: stacktrace,
      custom: %{
        "name" => describe_process(name)
      }
    }
  end

  defp handle_gen_fsm_error(_data) do
    :next
  end

  defp format_as_exception(reason, class) do
    case split_stacktrace(reason) do
      {error, stacktrace} ->
        case normalize(error, stacktrace) do
          %ErlangError{original: original} ->
            {class, describe_reason(original), stacktrace}

          exception ->
            class = class <> " (" <> inspect(exception.__struct__) <> ")"
            {class, exception_message(exception), stacktrace}
        end

      :error ->
        {class <> " (stop)", describe_reason(reason), _stacktrace = []}
    end
  end

  # The second element of these is data, even if it looks like a stacktrace or a call.
  defp split_stacktrace({tag, _data}) when tag in @data_tags, do: :error

  defp split_stacktrace({error, [_ | _] = maybe_stacktrace}) do
    case frames(maybe_stacktrace) do
      [_ | _] = stacktrace -> {error, stacktrace}
      [] -> :error
    end
  end

  defp split_stacktrace(_reason), do: :error

  # The stacktrace as Rollbax.Item needs it, without the arguments that the function of the first
  # entry can have. It is empty if this isn't a stacktrace. An entry that can't be shown, such as
  # a call on a term that isn't a module, is left out.
  defp frames(maybe_stacktrace) when length(maybe_stacktrace) > 0 do
    if Enum.all?(maybe_stacktrace, &is_tuple/1),
      do: Enum.flat_map(maybe_stacktrace, &frame/1),
      else: []
  end

  defp frames(_not_a_stacktrace), do: []

  defp frame({module, function, arguments, location})
       when is_atom(module) and is_atom(function) and length(arguments) >= 0 do
    frame({module, function, length(arguments), location})
  end

  defp frame({module, function, arity, location})
       when is_atom(module) and is_atom(function) and arity in 0..255 and length(location) >= 0 do
    [{module, function, arity, file_and_line(location)}]
  end

  defp frame({function, arguments, location})
       when is_function(function) and length(arguments) >= 0 do
    frame({function, length(arguments), location})
  end

  defp frame({function, arity, location})
       when is_function(function) and arity in 0..255 and length(location) >= 0 do
    [{function, arity, file_and_line(location)}]
  end

  defp frame(_entry), do: []

  defp file_and_line(location) do
    Enum.filter(location, fn
      {:file, file} -> is_list(file) and :io_lib.printable_unicode_list(file)
      {:line, line} -> is_integer(line)
      _other -> false
    end)
  end

  # A report must not be lost because its error can't be normalized.
  defp normalize(error, stacktrace) do
    Exception.normalize(:error, error, stacktrace)
  catch
    _kind, _reason -> %ErlangError{original: error}
  end

  # An exception is never asked for its message: Exception.blame/3 adds the arguments even to
  # those that normally have none.
  defp exception_message(%RuntimeError{message: message}) when is_binary(message) do
    String.replace_invalid(message)
  end

  defp exception_message(%FunctionClauseError{module: module, function: function, arity: arity})
       when is_atom(module) and is_atom(function) and arity in 0..255 do
    "no function clause matching in " <> Exception.format_mfa(module, function, arity)
  end

  defp exception_message(%UndefinedFunctionError{} = exception)
       when is_atom(exception.module) and is_atom(exception.function) and
              exception.arity in 0..255 do
    function = Exception.format_mfa(exception.module, exception.function, exception.arity)
    "function " <> function <> " is undefined"
  end

  defp exception_message(%ErlangError{original: reason}), do: describe_reason(reason)
  defp exception_message(%module{}), do: inspect(module) <> " (message omitted)"

  # Describes an exit reason, or an error that isn't an exception, without printing its terms.
  defp describe_reason({tag, _data} = reason) when tag in @data_tags, do: describe_shape(reason)

  # The exit of a failed call.
  defp describe_reason({reason, {module, function, arguments}})
       when is_atom(module) and is_atom(function) and length(arguments) >= 0 do
    call = Exception.format_mfa(module, function, length(arguments))

    "exited in: #{call}#{called_server(module, arguments)}\n    ** (EXIT) " <>
      describe_reason(reason)
  end

  defp describe_reason(%module{} = exception) when is_exception(exception) do
    "(#{inspect(module)}) #{exception_message(exception)}"
  end

  defp describe_reason(reason) do
    case split_stacktrace(reason) do
      {error, stacktrace} ->
        case normalize(error, stacktrace) do
          %ErlangError{original: original} -> describe_shape(original)
          exception -> describe_reason(exception)
        end

      :error ->
        describe_shape(reason)
    end
  end

  defp called_server(module, [server | _])
       when module in [GenServer, :gen_server, :gen_statem, :gen_event] and
              (is_atom(server) or is_pid(server)) do
    " to " <> inspect(server)
  end

  defp called_server(_module, _arguments), do: ""

  # A registered name can be any term, such as a Registry key with a value.
  defp describe_process(process) when is_pid(process), do: inspect(process)
  defp describe_process(name), do: describe_shape(name)

  defp describe_function(function) when is_function(function), do: inspect(function)
  defp describe_function(function), do: describe_shape(function)

  defp describe_shape(atom) when is_atom(atom), do: inspect(atom)
  defp describe_shape(%module{}), do: "%#{inspect(module)}{...}"

  defp describe_shape(tuple) when is_tuple(tuple) and is_atom(elem(tuple, 0)) do
    "{#{inspect(elem(tuple, 0))}, ...}"
  end

  defp describe_shape(_term), do: "(omitted)"

  defp charlist_contains?(charlist, part) do
    :string.find(charlist, part) != :nomatch
  end
end
