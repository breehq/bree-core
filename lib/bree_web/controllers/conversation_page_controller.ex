defmodule BreeWeb.ConversationPageController do
  @moduledoc """
  A conversation's page (ADR 0036): its tasks and their status, and the
  pending approvals of the conversation and its tasks (ADR 0035), for
  surfaces that can't carry an approval prompt. Only signed-in members of
  the conversation's organization see it, and for a conversation on GitHub
  only those who can read its repository, checked with their linked account.

  Each person sees Approve and Decline on the approvals they may decide,
  and Stop and Close on the tasks they may stop. Every decision goes through
  the same functions as the API and the CLI.
  """
  use BreeWeb, :controller

  import Ecto.Query
  alias Bree.{Approvals, Git, GitHub, Organizations, Repo, Tasks}
  alias Bree.Accounts.Organization
  alias Bree.Approvals.Approval
  alias Bree.Conversations.Conversation
  alias Bree.Git.Repository
  alias Bree.GitProviders.GitHub.App
  alias BreeWeb.{Pages, SignInController}

  # Options that need a token's setup scope through the API are decided there.
  @setup_options ["baseline"]

  @notices %{
    "approved" => {:ok, "Approved."},
    "declined" => {:ok, "Declined."},
    "stopped" => {:ok, "The task's work in progress was stopped."},
    "cancelled" => {:ok, "The task is closed."}
  }

  def show(conn, %{"id" => id} = params) do
    with {:ok, page} <- access(conn, id) do
      notice = Map.get(@notices, params["done"])
      render_page(conn, page, notice, 200)
    end
  end

  def decide(conn, %{"id" => id, "approval_id" => approval_id, "decision" => decision} = params)
      when decision in ["approve", "decline"] do
    with {:ok, page} <- access(conn, id) do
      Repo.with_org(page.scope.org.id, fn ->
        choice = if decision == "approve", do: {:approve, blank(params["option"])}, else: :decline

        result =
          cond do
            approval_id not in Enum.map(page.approvals, & &1.id) ->
              {:error, "That approval isn't pending in this conversation."}

            match?({:approve, o} when o in @setup_options, choice) ->
              {:error,
               "Adding to the network baseline is decided with: bree approvals approve #{approval_id} --option baseline"}

            true ->
              Approvals.decide(page.scope, approval_id, choice)
          end

        case result do
          {:ok, _} -> done(conn, id, if(decision == "approve", do: "approved", else: "declined"))
          {:error, reason} -> render_page(conn, reload(page), {:error, refusal(reason)}, 409)
        end
      end)
    end
  end

  def task(conn, %{"id" => id, "task_id" => task_id, "action" => action})
      when action in ["stop", "cancel"] do
    with {:ok, page} <- access(conn, id) do
      Repo.with_org(page.scope.org.id, fn ->
        case Enum.find(page.tasks, &(&1.task.id == task_id)) do
          %{stoppable: true, task: task} ->
            result =
              if action == "stop",
                do: Tasks.stop(task, page.scope.principal),
                else: Tasks.cancel(task, page.scope.principal)

            case result do
              {:ok, _} -> done(conn, id, if(action == "stop", do: "stopped", else: "cancelled"))
              {:error, reason} -> render_page(conn, reload(page), {:error, refusal(reason)}, 502)
            end

          _ ->
            render_page(conn, page, {:error, "You can't stop that task from here."}, 403)
        end
      end)
    end
  end

  defp done(conn, id, what), do: redirect(conn, to: "/conversations/#{id}?done=#{what}")

  defp blank(v) when v in [nil, ""], do: nil
  defp blank(v), do: v

  ## Who may see it

  defp access(conn, id) do
    with {:ok, user} <- signed_in(conn, id),
         {:ok, conversation, org} <- find(id),
         {:ok, scope} <- member(user, org) do
      Repo.with_org(org.id, fn ->
        thread = GitHub.Threads.for_conversation(conversation.id)
        repo = thread && Repo.get!(Repository, thread.repository_id)

        case repo && Git.check_readable(repo, scope.principal) do
          {:error, _} ->
            refuse(
              conn,
              "You can't see this conversation",
              "It's about #{repo.path}, which your linked GitHub account can't read.",
              403
            )

          _ ->
            {:ok, load(%{scope: scope, conversation: conversation, thread: thread, repo: repo})}
        end
      end)
    else
      {:error, %Plug.Conn{} = conn} -> conn
      {:error, :not_found} -> not_found(conn)
    end
  end

  defp signed_in(conn, id) do
    case SignInController.current_user(conn) do
      nil -> {:error, SignInController.sign_in_then(conn, "/conversations/" <> id)}
      user -> {:ok, user}
    end
  end

  defp find(id) do
    Repo.system(fn ->
      with {:ok, id} <- Ecto.UUID.cast(id),
           %Conversation{app_id: nil} = c <- Repo.get(Conversation, id) do
        {:ok, c, Repo.get!(Organization, c.org_id)}
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  # A conversation of an organization the person isn't in is answered as one that doesn't exist.
  defp member(user, org) do
    case Organizations.scope_for(user, org.slug) do
      {:ok, %{principal: %{kind: "human"}} = scope} -> {:ok, scope}
      _ -> {:error, :not_found}
    end
  end

  ## What it shows

  defp reload(page), do: Repo.with_org(page.scope.org.id, fn -> load(page) end)

  defp load(%{scope: scope, conversation: conversation} = page) do
    principal = scope.principal
    tasks = Tasks.list(conversation.id)
    repos = Repo.all(from r in Repository, where: r.id in ^Enum.map(tasks, & &1.repository_id))
    readable = Map.new(repos, &{&1.id, Git.check_readable(&1, principal) == :ok})
    paths = Map.new(repos, &{&1.id, &1.path})

    pending =
      Repo.all(
        from a in Approval,
          where:
            a.org_id == ^scope.org.id and a.status == "pending" and
              (a.conversation_id == ^conversation.id or a.task_id in ^Enum.map(tasks, & &1.id)),
          order_by: a.inserted_at
      )

    {visible, others} =
      Enum.split_with(pending, &(principal.role == "owner" or &1.principal_id == principal.id))

    views =
      for t <- Enum.reverse(tasks) do
        %{
          task: t,
          repository: paths[t.repository_id],
          status: Bree.GitHub.Posting.status_label(t),
          stoppable: readable[t.repository_id] == true and t.status in ["working", "idle"]
        }
      end

    {closed, open} = Enum.split_with(views, &(&1.task.status in ["cancelled", "expired"]))

    Map.merge(page, %{
      tasks: open,
      closed: closed,
      closes: closes(Tasks.settings_in_effect(scope.org.id)),
      approvals: Enum.map(visible, &Approvals.view(&1, principal)),
      others: length(others)
    })
  end

  # When an idle task closes by itself (ADR 0032).
  defp closes(%{pull_request_closed_hours: pr, inactive_hours: inactive}),
    do:
      "It closes by itself #{period(pr)} after its pull request is merged or closed, " <>
        "or after #{period(inactive)} without activity."

  defp period(hours) when rem(hours, 24) == 0 and hours >= 48, do: "#{div(hours, 24)} days"
  defp period(24), do: "a day"
  defp period(1), do: "an hour"
  defp period(hours), do: "#{hours} hours"

  defp render_page(conn, page, notice, status) do
    Pages.render(
      conn,
      :conversation,
      page.conversation.title || "Conversation",
      %{
        conversation: page.conversation,
        org: page.scope.org,
        where: where(page),
        tasks: page.tasks,
        closed: page.closed,
        closes: page.closes,
        approvals:
          Enum.map(page.approvals, fn a ->
            Map.update!(a, :options, &(&1 -- @setup_options))
          end),
        others: page.others,
        notice: notice
      },
      status,
      wide: true
    )
  end

  defp where(%{thread: %{} = thread, repo: repo}) do
    kind = if thread.kind == "pull_request", do: "pull", else: "issues"

    {"#{repo.path}##{thread.number}",
     App.web_url() <> "/" <> repo.path <> "/" <> kind <> "/" <> Integer.to_string(thread.number)}
  end

  defp where(page) do
    if Bree.Slack.Threads.for_conversation(page.conversation.id),
      do: {"a Slack thread", nil},
      else: nil
  end

  defp refusal(:not_found), do: "That approval is gone."
  defp refusal({:not_pending, status}), do: "It's already #{status}."
  defp refusal(:forbidden), do: "You can't decide this."
  defp refusal(:not_an_owner), do: "Only an owner can decide this."
  defp refusal({:forbidden, why}), do: why
  defp refusal({:invalid, why}), do: why
  defp refusal(message) when is_binary(message), do: message
  defp refusal(other), do: inspect(other)

  defp not_found(conn),
    do:
      refuse(
        conn,
        "Not found",
        "There's no such conversation, or you aren't a member of its organization.",
        404
      )

  defp refuse(conn, heading, body, status),
    do: Pages.render(conn, :message, heading, %{heading: heading, body: body}, status)
end
