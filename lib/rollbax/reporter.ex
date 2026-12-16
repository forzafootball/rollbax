defmodule Rollbax.Reporter do
  @moduledoc """
  Behaviour to be implemented by Rollbax reporters that wish to report `:logger` crash events to
  Rollbar.

  `Rollbax.Logger` attaches ahead of `:logger_translator`, synthesizes supported `:error` events
  (`GenServer`, `:gen_event`, `Task`, `:error_logger.error_msg`, and plain processes;
  `:gen_statem` is not translated) into `(:error, {pid, format, args})` tuples, and invokes
  `c:handle_event/2` synchronously in the logging process. Custom reporters should therefore be
  fast and tag any diagnostic logs with `rollbax: false` to avoid re-entering on Erlang-format
  `:logger.error/2` events. Reporter failures are caught and logged with `rollbax: false`
  metadata so the primary filter is not evicted. See `Rollbax.Logger` for more information.
  """

  @callback handle_event(type :: term, event :: term) :: Rollbax.Exception.t() | :next | :ignore
end
