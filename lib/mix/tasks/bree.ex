defmodule Mix.Tasks.Bree do
  @shortdoc "Talk to Bree through the core's API (the dev test harness)"
  @moduledoc """
  A command-line client for the core's API. Run the core first (`mix phx.server`).

      mix bree setup [--as HANDLE] [--name NAME]   create the dev org and a principal, save its token
      mix bree new [TITLE]                         start a conversation
      mix bree list                                list conversations
      mix bree show CONVERSATION                   a conversation and its tasks
      mix bree say CONVERSATION TEXT               message the front agent, print its reply
      mix bree watch CONVERSATION [--wait S]       follow the front agent's events
      mix bree task TASK                           a task's status
      mix bree task-say TASK TEXT                  steer a task directly, print the task agent's reply
      mix bree task-watch TASK [--wait S]          follow a task's events
      mix bree cancel TASK                         cancel a task

  `--as HANDLE` picks the principal (default `eldar`); its token is read from
  `<home repo>/.dev/core-tokens/HANDLE`, or from `BREE_TOKEN`. `BREE_URL` defaults
  to `http://localhost:4100`. Add `--json` to print raw JSON.
  """
  use Mix.Task

  @switches [as: :string, name: :string, wait: :integer, after: :integer, json: :boolean]

  @impl true
  def run(argv) do
    {opts, args} = OptionParser.parse!(argv, strict: @switches)

    case args do
      ["setup"] -> setup(opts)
      _ -> client(args, opts)
    end
  end

  defp setup(opts) do
    Mix.Task.run("app.start")
    handle = opts[:as] || "eldar"
    alias Bree.Accounts

    org =
      Accounts.get_organization_by_slug("dev") ||
        elem(Accounts.create_organization(%{name: "Dev", slug: "dev", atespace: "bree-dev"}), 1)

    Bree.Repo.put_org(org.id)

    principal =
      Accounts.get_principal_by_handle(org, handle) ||
        elem(
          Accounts.create_principal(org, %{
            kind: "human",
            handle: handle,
            name: opts[:name] || String.capitalize(handle)
          }),
          1
        )

    {:ok, token} = Accounts.issue_api_token(principal, "dev cli")
    path = token_path(handle)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, token)
    File.chmod!(path, 0o600)
    Mix.shell().info("#{principal.name} (@#{handle}) in org #{org.slug}; token saved to #{path}")
  end

  defp client(args, opts) do
    Application.ensure_all_started(:req)
    c = %{req: req(opts), json: opts[:json] || false}

    case args do
      ["new" | title] ->
        post(c, "/conversations", %{title: Enum.join(title, " ") |> nil_if_empty()}) |> print(c)

      ["list"] ->
        get(c, "/conversations") |> print(c)

      ["show", id] ->
        get(c, "/conversations/#{id}") |> print(c)

      ["say", id | text] ->
        say(
          c,
          "/conversations/#{id}",
          get(c, "/conversations/#{id}")["front_agent"]["last_seq"],
          text
        )

      ["watch", id] ->
        watch(c, "/conversations/#{id}/events", opts[:after] || 0, opts[:wait] || 60, nil)

      ["task", id] ->
        get(c, "/tasks/#{id}") |> print(c)

      ["task-say", id | text] ->
        say(c, "/tasks/#{id}", last_seq(c, "/tasks/#{id}/events"), text)

      ["task-watch", id] ->
        watch(c, "/tasks/#{id}/events", opts[:after] || 0, opts[:wait] || 60, nil)

      ["cancel", id] ->
        post(c, "/tasks/#{id}/cancel", %{}) |> print(c)

      _ ->
        Mix.raise("unknown command; see `mix help bree`")
    end
  end

  defp say(c, base, cursor, text) do
    %{"turn" => %{"id" => turn_id}} = post(c, base <> "/messages", %{body: Enum.join(text, " ")})
    watch(c, base <> "/events", cursor || 0, 30, turn_id)
  end

  # Follows events from `cursor`. With a `turn_id`, prints that turn and returns when it ends.
  defp watch(c, path, cursor, wait, turn_id) do
    me = self()

    into = fn {:data, data}, {req, resp} ->
      buf = Req.Response.get_private(resp, :buf, "") <> data
      {lines, [rest]} = buf |> String.split("\n") |> Enum.split(-1)
      for l <- lines, l != "", do: send(me, {:line, Jason.decode!(l)})
      {:cont, {req, Req.Response.put_private(resp, :buf, rest)}}
    end

    task =
      Task.async(fn ->
        Req.get!(c.req,
          url: path,
          params: [after: cursor, wait: wait],
          into: into,
          receive_timeout: (wait + 10) * 1000
        )
      end)

    {cursor, done} = drain(c, cursor, turn_id, task)

    cond do
      done -> :ok
      turn_id -> watch(c, path, cursor, wait, turn_id)
      true -> :ok
    end
  end

  defp drain(c, cursor, turn_id, task) do
    receive do
      {:line, e} ->
        if turn_id == nil or e["turn_id"] == turn_id, do: render(c, e)

        ended =
          turn_id != nil and e["turn_id"] == turn_id and
            e["type"] in ["turn_completed", "turn_failed"]

        if ended do
          Task.shutdown(task, :brutal_kill)
          {e["seq"], true}
        else
          drain(c, e["seq"], turn_id, task)
        end

      {ref, _} when ref == task.ref ->
        Process.demonitor(ref, [:flush])
        {cursor, false}
    end
  end

  defp render(%{json: true}, e), do: IO.puts(Jason.encode!(e))

  defp render(_c, %{"type" => type, "event" => ev}) do
    case {type, ev} do
      {"turn_started", %{"principal" => p, "prompt" => prompt}} ->
        IO.puts(
          IO.ANSI.faint() <>
            "── turn for #{p["display_name"]}: #{first_line(prompt)}" <> IO.ANSI.reset()
        )

      {"acp_update",
       %{
         "acp" => %{
           "update" => %{"sessionUpdate" => "agent_message_chunk", "content" => %{"text" => t}}
         }
       }} ->
        IO.write(t)

      {"acp_update",
       %{"acp" => %{"update" => %{"sessionUpdate" => "tool_call", "title" => title}}}} ->
        IO.puts(IO.ANSI.cyan() <> "\n[tool] " <> title <> IO.ANSI.reset())

      {"turn_completed", %{"stop_reason" => r}} ->
        IO.puts(IO.ANSI.faint() <> "\n── end (#{r})" <> IO.ANSI.reset())

      {"turn_failed", %{"error" => err}} ->
        IO.puts(IO.ANSI.red() <> "\n── failed: #{err}" <> IO.ANSI.reset())

      _ ->
        :ok
    end
  end

  defp first_line(prompt) do
    text = Enum.map_join(prompt, " ", &(&1["text"] || ""))

    text
    |> String.split("\n", trim: true)
    |> Enum.take(3)
    |> Enum.join(" ")
    |> String.slice(0, 120)
  end

  defp last_seq(c, path) do
    %Req.Response{body: body} =
      Req.get!(c.req, url: path, params: [after: 0, wait: 0], decode_body: false)

    body
    |> String.split("\n", trim: true)
    |> List.last()
    |> then(&(&1 && Jason.decode!(&1)["seq"])) || 0
  end

  defp get(c, path), do: ok!(Req.get!(c.req, url: path))
  defp post(c, path, body), do: ok!(Req.post!(c.req, url: path, json: body))

  defp ok!(%Req.Response{status: s, body: body}) when s in 200..299, do: body
  defp ok!(%Req.Response{status: s, body: body}), do: Mix.raise("HTTP #{s}: #{inspect(body)}")

  defp print(body, _c), do: IO.puts(Jason.encode!(body, pretty: true))

  defp req(opts) do
    handle = opts[:as] || "eldar"

    token =
      System.get_env("BREE_TOKEN") ||
        case File.read(token_path(handle)) do
          {:ok, t} -> String.trim(t)
          _ -> Mix.raise("no token for @#{handle}: run `mix bree setup --as #{handle}`")
        end

    Req.new(
      base_url: (System.get_env("BREE_URL") || "http://localhost:4100") <> "/api/v0",
      headers: [{"authorization", "Bearer " <> token}],
      retry: false,
      receive_timeout: 60_000
    )
  end

  defp token_path(handle), do: Path.expand("../.dev/core-tokens/#{handle}", File.cwd!())
  defp nil_if_empty(""), do: nil
  defp nil_if_empty(s), do: s
end
