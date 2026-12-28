defmodule Rollbax.Logger do
  @moduledoc """
  A module that can be used to report crashes and exits to Rollbar.

  In Elixir and Erlang, crashes from GenServers and other processes are reported through
  `:logger`. When enabled, this module attaches an OTP `:logger` primary filter ahead of
  `:logger_translator` so structured OTP crash reports are captured before Elixir translates them
  into strings.

  In order to use this functionality, you must configure the `:rollbax` application to report
  crashes with:

      config :rollbax, :enable_crash_reports, true

  All the configuration options for reporting crashes are documented in detail below. If you are
  upgrading from an older version of Rollbax that used this module as a logger backend via
  `config :logger, backends: [:console, Rollbax.Logger]` this config should be removed.

  `Rollbax.Logger` implements a mechanism of reporting based on *reporters*, which are modules
  that implement the `Rollbax.Reporter` behaviour. Supported `:error` events (`GenServer`,
  `:gen_event`, `Task`, `:error_logger.error_msg`, and plain processes; `:gen_statem` is not
  translated) without a remote group leader or `rollbax: false` metadata are synthesized into
  `(:error, {pid, format, args})` tuples and run through the list of reporters; each reporter's
  `c:Rollbax.Reporter.handle_event/2` callback determines what happens next:

    * when the callback returns a `Rollbax.Exception` struct, the exception is reported to Rollbar
      and no other reporters are called

    * when the callback returns `:next`, the reporter is skipped and Rollbax moves on to the next
      reporter

    * when the callback returns `:ignore`, the reported message is ignored and no more reporters
      are tried.

  Reporters execute synchronously in the logging process, so custom reporters should be fast and
  avoid emitting unsuppressed Erlang-format `:logger.error/2` events (tag diagnostic logs with
  `rollbax: false`). Any exception, throw, or exit raised by a reporter is caught and logged with
  `rollbax: false` metadata so the primary filter is never evicted.

  The list of reporters can be configured in the `:reporters` key in the `:rollbax` application
  configuration. By default this list only contains `Rollbax.Reporter.Standard`, which reports what
  crashed and where, but not the contents of the process (see its documentation for more
  information). Rollbax also comes equipped with a
  `Rollbax.Reporter.Silencing` reporter that doesn't report anything it receives. For examples on
  how to provide your own reporters, look at the source for `Rollbax.Reporter.Standard`.

  ## Configuration

  The following reporting-related options can be used to configure the `:rollbax` application:

    * `:enable_crash_reports` (boolean) - when `true`, `Rollbax.Logger` is attached as an
      OTP `:logger` primary filter and the whole reporting flow described above is executed.

    * `:reporters` (list) - a list of modules implementing the `Rollbax.Reporter` behaviour.
      Defaults to `[Rollbax.Reporter.Standard]`.

  """

  require Logger

  @default_reporters [Rollbax.Reporter.Standard]

  @doc false
  def attach(nil) do
    attach(@default_reporters)
  end

  def attach(reporters) when is_list(reporters) do
    :ok = detach()
    # `:logger.add_primary_filter/2` prepends ahead of `:logger_translator` so structured OTP
    # crash reports reach `filter/2` before Elixir translates them into strings.
    :ok = :logger.add_primary_filter(__MODULE__, {&__MODULE__.filter/2, %{reporters: reporters}})
  end

  @doc false
  def detach() do
    case :logger.remove_primary_filter(__MODULE__) do
      :ok -> :ok
      {:error, {:not_found, _}} -> :ok
    end
  end

  @doc false
  def filter(%{meta: %{rollbax: false}}, _config) do
    :ignore
  end

  def filter(%{meta: %{gl: gl}}, _config) when is_pid(gl) and node(gl) != node() do
    :ignore
  end

  def filter(%{level: :error, msg: msg, meta: meta}, %{reporters: reporters}) do
    case translate_error(msg) do
      {format, data} ->
        pid = Map.get(meta, :pid)
        safe_run_reporters(reporters, :error, {pid, format, data})

      :ignore ->
        :ok
    end

    :ignore
  end

  def filter(_event, _config) do
    :ignore
  end

  # Synthesizes legacy `:error_logger` format prefixes and argument lists expected by
  # `Rollbax.Reporter.Standard` and external custom reporters.
  defp translate_error(
         {:report,
          %{
            label: {:gen_server, :terminate},
            name: name,
            last_message: last_message,
            state: state,
            reason: reason
          }}
       ) do
    {~c"** Generic server ", [name, last_message, state, reason]}
  end

  defp translate_error(
         {:report,
          %{
            label: {:gen_event, :terminate},
            handler: handler,
            name: manager,
            last_message: last_message,
            state: state,
            reason: reason
          }}
       ) do
    unwrapped_reason =
      case reason do
        {:EXIT, inner} -> inner
        other -> other
      end

    {~c"** gen_event handler ", [handler, manager, last_message, state, unwrapped_reason]}
  end

  defp translate_error(
         {:report,
          %{
            label: {Task.Supervisor, :terminating},
            report: %{
              name: name,
              starter: starter,
              function: function,
              args: args,
              reason: reason
            }
          }}
       ) do
    {~c"** Task ", [name, starter, function, args, reason]}
  end

  defp translate_error(
         {:report, %{label: {:error_logger, :error_msg}, format: format, args: args}}
       )
       when is_list(format) and is_list(args) do
    {format, args}
  end

  defp translate_error({~c"Error in process " ++ _ = format, [crash_pid, _node, reason]}) do
    {format, [crash_pid, reason]}
  end

  defp translate_error({format, data}) when is_list(format) and is_list(data) do
    {format, data}
  end

  defp translate_error(_msg) do
    :ignore
  end

  defp safe_run_reporters(reporters, level, event) do
    run_reporters(reporters, level, event)
  rescue
    exception ->
      Logger.error(
        "(Rollbax) reporter failed: #{Exception.format(:error, exception, __STACKTRACE__)}",
        rollbax: false
      )
  catch
    kind, reason ->
      Logger.error(
        "(Rollbax) reporter failed: #{Exception.format(kind, reason, __STACKTRACE__)}",
        rollbax: false
      )
  end

  defp run_reporters([reporter | rest], level, event) do
    case reporter.handle_event(level, event) do
      %Rollbax.Exception{} = exception ->
        Rollbax.report_exception(exception)

      :next ->
        run_reporters(rest, level, event)

      :ignore ->
        :ok
    end
  end

  defp run_reporters([], _level, _event) do
    :ok
  end
end
