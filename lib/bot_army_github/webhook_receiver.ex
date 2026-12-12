defmodule BotArmyGithub.WebhookReceiver do
  @moduledoc "Receives GitHub webhooks and fans them into NATS."

  use Plug.Router
  require Logger

  plug(Plug.Logger)

  plug(:match)
  plug(:dispatch)

  # No Plug.Parsers here on purpose. A signature is an HMAC over the *bytes GitHub sent*,
  # and a parser that has already decoded those bytes leaves nothing to check the
  # signature against. So the route reads the raw body itself and verifies first.
  @max_body 2_000_000

  post "/" do
    case read_raw_body(conn) do
      {:ok, raw, conn} ->
        case verify_webhook(conn, raw) do
          :ok ->
            case Jason.decode(raw) do
              {:ok, payload} when is_map(payload) ->
                handle_webhook(conn, payload)
                send_resp(conn, 202, "accepted")

              _ ->
                Logger.warning("github.webhook.invalid_json")
                send_resp(conn, 400, "invalid_json")
            end

          {:error, :not_configured} ->
            # Fail closed. github.webhook.secret_not_configured used to return :ok, which
            # meant an endpoint on the LAN accepted any POST that looked like JSON and
            # published whatever it said. No secret is arranged, so no request is trusted.
            Logger.error("github.webhook.secret_not_configured")
            send_resp(conn, 503, "webhook_secret_not_configured")

          {:error, :invalid} ->
            Logger.warning("github.webhook.invalid_signature")
            send_resp(conn, 401, "invalid_signature")
        end

      {:error, :too_large} ->
        send_resp(conn, 413, "body_too_large")

      {:error, reason} ->
        send_resp(conn, 400, "unreadable_body: #{inspect(reason)}")
    end
  end

  match _ do
    send_resp(conn, 404, "not_found")
  end

  @doc """
  Verify `x-hub-signature-256` against the raw body, with the configured secret.

  Three outcomes, and the middle one is the point: `{:error, :not_configured}` means the
  caller must refuse. A receiver that treats "no secret" as "verified" is not a receiver
  with an optional feature; it is an open door that logs a warning.

  The `true -> :ok` branch this replaces was a stub that logged nothing, so even a
  configured secret verified nothing.
  """
  def verify_webhook(conn, raw_body) when is_binary(raw_body) do
    case System.get_env("GITHUB_WEBHOOK_SECRET") do
      secret when is_binary(secret) and secret != "" ->
        conn
        |> Plug.Conn.get_req_header("x-hub-signature-256")
        |> List.first()
        |> matches_hmac?(secret, raw_body)

      _ ->
        {:error, :not_configured}
    end
  end

  defp matches_hmac?("sha256=" <> sent, secret, raw_body) do
    expected =
      :crypto.mac(:hmac, :sha256, secret, raw_body)
      |> Base.encode16(case: :lower)

    if byte_size(sent) == byte_size(expected) and
         Plug.Crypto.secure_compare(String.downcase(sent), expected) do
      :ok
    else
      {:error, :invalid}
    end
  end

  defp matches_hmac?(_signature, _secret, _raw_body), do: {:error, :invalid}

  defp read_raw_body(conn, acc \\ "") do
    case Plug.Conn.read_body(conn, length: @max_body, read_length: 100_000, read_timeout: 5_000) do
      {:ok, chunk, conn} ->
        {:ok, acc <> chunk, conn}

      {:more, chunk, _conn} when byte_size(acc) + byte_size(chunk) > @max_body ->
        {:error, :too_large}

      {:more, chunk, conn} ->
        read_raw_body(conn, acc <> chunk)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The event name is a *header* (`x-github-event`). Reading it out of the body — as this
  # did — yielded "webhook" for every request, so every event fell through to the
  # unhandled branch and no webhook ever published anything.
  defp handle_webhook(conn, payload) do
    event_type = Map.get(payload, "action", Map.get(payload, "zen", "unknown"))

    event_name =
      conn
      |> Plug.Conn.get_req_header("x-github-event")
      |> List.first()
      |> Kernel.||("webhook")

    repo = Map.get(payload, "repository", %{})
    repo_name = Map.get(repo, "full_name", "unknown/unknown")

    case event_name do
      "pull_request" ->
        handle_pr_event(payload, event_type, repo_name)

      "issues" ->
        handle_issue_event(payload, event_type, repo_name)

      "workflow_run" ->
        handle_workflow_event(payload, event_type, repo_name)

      _ ->
        Logger.debug("github.webhook.unhandled_event", event: event_name)
    end
  end

  defp handle_pr_event(payload, action, repo_name)
       when action in ["opened", "reopened", "review_requested"] do
    pr = Map.get(payload, "pull_request", %{})
    number = Map.get(pr, "number")
    title = Map.get(pr, "title", "Untitled PR")
    html_url = Map.get(pr, "html_url", "")

    Logger.info("github.pr.#{action}", repo: repo_name, number: number, title: title)

    publish_to_nats("github.pr.#{action}", %{
      "repo" => repo_name,
      "number" => number,
      "title" => title,
      "url" => html_url,
      "action" => action
    })
  end

  defp handle_pr_event(_payload, _action, _repo_name), do: :ok

  defp handle_issue_event(payload, action, repo_name) when action in ["opened", "closed"] do
    issue = Map.get(payload, "issue", %{})
    number = Map.get(issue, "number")
    title = Map.get(issue, "title", "Untitled Issue")
    html_url = Map.get(issue, "html_url", "")

    Logger.info("github.issue.#{action}", repo: repo_name, number: number, title: title)

    publish_to_nats("github.issue.#{action}", %{
      "repo" => repo_name,
      "number" => number,
      "title" => title,
      "url" => html_url,
      "action" => action
    })
  end

  defp handle_issue_event(_payload, _action, _repo_name), do: :ok

  defp handle_workflow_event(payload, _action, repo_name) do
    workflow_run = Map.get(payload, "workflow_run", %{})
    status = Map.get(workflow_run, "conclusion", "unknown")
    name = Map.get(workflow_run, "name", "Workflow")

    case status do
      "failure" ->
        Logger.info("github.ci.failed", repo: repo_name, workflow: name)

        publish_to_nats("github.ci.failed", %{
          "repo" => repo_name,
          "workflow" => name,
          "status" => status
        })

      "success" ->
        Logger.debug("github.ci.passed", repo: repo_name, workflow: name)

        publish_to_nats("github.ci.passed", %{
          "repo" => repo_name,
          "workflow" => name,
          "status" => status
        })

      _ ->
        :ok
    end
  end

  defp publish_to_nats(subject, payload) do
    case GenServer.call(BotArmyLibraryRuntime.NATS.Connection, :get_connection, 2_000) do
      {:ok, conn} ->
        Gnat.pub(conn, subject, Jason.encode!(payload))
        :ok

      {:error, reason} ->
        Logger.error("github.webhook.publish_failed", reason: inspect(reason), subject: subject)
    end
  end
end
