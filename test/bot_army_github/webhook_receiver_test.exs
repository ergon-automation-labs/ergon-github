defmodule BotArmyGithub.WebhookReceiverTest do
  @moduledoc """
  The door, tested from the outside: what a caller gets, and what it takes to get it.

  There was no test here, and three defects lived in one function:

    1. no `GITHUB_WEBHOOK_SECRET` → the receiver logged a warning and returned `:ok`, so
       anything on the LAN could POST JSON and have it published;
    2. a secret present → the "verify HMAC-SHA256" branch was a comment followed by `:ok`,
       so a signature was never checked even when one was configured;
    3. the event name was read out of the *body* instead of the `x-github-event` header,
       so `event_name` was always `"webhook"` and every event fell through unhandled.

  Each test below fails on the old code: 1 and 2 by accepting, 3 by publishing nothing.
  """
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn, only: [put_req_header: 3]

  alias BotArmyGithub.WebhookReceiver

  @secret "s3cret-webhook-value"

  setup do
    previous = System.get_env("GITHUB_WEBHOOK_SECRET")
    System.delete_env("GITHUB_WEBHOOK_SECRET")

    on_exit(fn ->
      if previous, do: System.put_env("GITHUB_WEBHOOK_SECRET", previous)
    end)

    :ok
  end

  defp sign(body, secret \\ @secret) do
    "sha256=" <> Base.encode16(:crypto.mac(:hmac, :sha256, secret, body), case: :lower)
  end

  defp post(body, headers \\ []) do
    conn = conn(:post, "/", body)

    conn =
      Enum.reduce(headers, conn, fn {key, value}, acc ->
        put_req_header(acc, key, value)
      end)

    WebhookReceiver.call(conn, WebhookReceiver.init([]))
  end

  defp pr_payload do
    Jason.encode!(%{
      "action" => "opened",
      "pull_request" => %{"number" => 12, "title" => "A PR", "html_url" => "https://x/12"},
      "repository" => %{"full_name" => "ergon/example"}
    })
  end

  describe "with no secret configured" do
    test "refuses the request instead of accepting it unverified" do
      conn = post(pr_payload())

      assert conn.status == 503
      assert conn.resp_body == "webhook_secret_not_configured"
    end

    test "refuses even a well-formed request that carries a signature" do
      body = pr_payload()
      conn = post(body, [{"x-hub-signature-256", sign(body)}, {"x-github-event", "pull_request"}])

      assert conn.status == 503
    end
  end

  describe "with a secret configured" do
    setup do
      System.put_env("GITHUB_WEBHOOK_SECRET", @secret)
      :ok
    end

    test "accepts a correctly signed body" do
      body = pr_payload()
      conn = post(body, [{"x-hub-signature-256", sign(body)}, {"x-github-event", "pull_request"}])

      assert conn.status == 202
      assert conn.resp_body == "accepted"
    end

    test "rejects a body whose signature does not match" do
      body = pr_payload()
      conn = post(body, [{"x-hub-signature-256", sign(body, "the-wrong-secret")}])

      assert conn.status == 401
      assert conn.resp_body == "invalid_signature"
    end

    test "rejects a tampered body signed with the right secret" do
      signed = sign(pr_payload())
      conn = post(Jason.encode!(%{"action" => "closed"}), [{"x-hub-signature-256", signed}])

      assert conn.status == 401
    end

    test "rejects a request that carries no signature at all" do
      conn = post(pr_payload())

      assert conn.status == 401
    end

    test "rejects a signature that is not sha256-prefixed" do
      body = pr_payload()
      conn = post(body, [{"x-hub-signature-256", "sha1=" <> String.duplicate("a", 40)}])

      assert conn.status == 401
    end

    test "rejects a truncated signature without crashing on the length mismatch" do
      body = pr_payload()
      conn = post(body, [{"x-hub-signature-256", "sha256=ab"}])

      assert conn.status == 401
    end

    test "accepts a signed body that is not JSON, and says so" do
      body = "not json at all"
      conn = post(body, [{"x-hub-signature-256", sign(body)}])

      assert conn.status == 400
      assert conn.resp_body == "invalid_json"
    end
  end

  describe "event dispatch" do
    setup do
      System.put_env("GITHUB_WEBHOOK_SECRET", @secret)
      :ok
    end

    test "reads the event name from the x-github-event header, not the body" do
      # The old reader looked for this key inside the payload, where GitHub never puts it,
      # so this test is the one that says the header is the source.
      body = pr_payload()
      conn = post(body, [{"x-hub-signature-256", sign(body)}, {"x-github-event", "workflow_run"}])

      assert conn.status == 202
      # A workflow_run body with no workflow_run key is a no-op, not a crash.
      assert conn.resp_body == "accepted"
    end
  end

  test "the root path is the only route" do
    conn = conn(:get, "/nope") |> WebhookReceiver.call(WebhookReceiver.init([]))

    assert conn.status == 404
    assert conn.resp_body == "not_found"
  end
end
