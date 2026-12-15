defmodule Bree.LogFormatter do
  @moduledoc """
  Formats log events as one JSON object per line (ADR 0015): `time`, `level`,
  `msg`, `service`, `node`, and the correlation keys in the event's metadata. Only
  listed keys are written, so metadata can never carry a secret into the logs.
  A message logged with `secret: true` is withheld: only the console sees it.
  An event that can't be formatted still gets a line, so a crash report is never lost.
  """

  @keys ~w(request_id org_id principal_id agent_id sandbox workflow_instance run_id task_id environment build_id
           tree template warm_tag image trace_id git_app provider event delivery
           team_id channel thread_ts slack_message slack_post message_id conversation_id
           job worker queue attempt claim epoch instance wait_reason waited_ms agent_kind
           error_code repository pull_request expired_reason github_thread github_mention github_post
           number)a

  def format(%{level: level, msg: msg, meta: meta} = event, _config) do
    line(level, msg, meta)
  rescue
    e ->
      msg =
        if event.meta[:secret], do: {:string, "(withheld)"}, else: {:string, inspect(event.msg)}

      line(event.level, msg, Map.put(%{}, :formatter_error, Exception.message(e)))
  end

  defp line(level, msg, meta) do
    msg = if meta[:secret], do: {:string, "(withheld: this message carries a secret)"}, else: msg

    fields =
      for key <- @keys, value = meta[key], value != nil, into: %{} do
        {key, scalar(value)}
      end

    time =
      meta |> Map.get(:time, :os.system_time(:microsecond)) |> DateTime.from_unix!(:microsecond)

    [
      Jason.encode_to_iodata!(
        Map.merge(fields, %{
          time: DateTime.to_iso8601(time),
          level: level,
          msg: message(msg),
          service: "bree-core",
          node: Atom.to_string(node())
        })
        |> Map.merge(Map.take(meta, [:formatter_error]))
      ),
      ?\n
    ]
  end

  defp message({:string, s}), do: text(s)
  defp message({:report, report}), do: inspect(report)

  defp message({format, args}) when is_list(args),
    do: format |> :io_lib.format(args) |> text()

  defp text(chardata) do
    case :unicode.characters_to_binary(chardata) do
      text when is_binary(text) -> text
      {_, good, rest} -> good <> String.replace_invalid(IO.iodata_to_binary(rest))
    end
  end

  defp scalar(v) when is_binary(v) or is_number(v) or is_boolean(v), do: v
  defp scalar(v) when is_atom(v), do: Atom.to_string(v)
  defp scalar(v), do: inspect(v)
end
