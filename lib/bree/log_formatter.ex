defmodule Bree.LogFormatter do
  @moduledoc """
  Formats log events as one JSON object per line (ADR 0015): `time`, `level`,
  `msg`, `service`, `node`, and the correlation keys in the event's metadata. Only
  listed keys are written, so metadata can never carry a secret into the logs.
  A message logged with `secret: true` is withheld: only the console sees it.
  """

  @keys ~w(request_id org_id principal_id agent_id actor run_id task_id environment build_id
           tree template warm_tag image trace_id git_app provider event delivery
           team_id channel thread_ts slack_message slack_post message_id conversation_id
           job worker queue attempt claim epoch instance)a

  def format(%{level: level, msg: msg, meta: meta}, _config) do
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
      ),
      ?\n
    ]
  end

  defp message({:string, s}), do: IO.chardata_to_string(s)
  defp message({:report, report}), do: inspect(report)

  defp message({format, args}) when is_list(args),
    do: format |> :io_lib.format(args) |> IO.chardata_to_string()

  defp scalar(v) when is_binary(v) or is_number(v) or is_boolean(v), do: v
  defp scalar(v) when is_atom(v), do: Atom.to_string(v)
  defp scalar(v), do: inspect(v)
end
