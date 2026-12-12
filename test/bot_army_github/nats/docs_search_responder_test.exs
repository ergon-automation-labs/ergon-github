defmodule BotArmyGithub.NATS.DocsSearchResponderTest do
  use ExUnit.Case, async: true

  alias BotArmyGithub.NATS.DocsSearchResponder

  # Regression (2026-12-12): the supervisor was given `{Module, args}` while the
  # module defined no child_spec/1, so `Application.start/2` exited and the bot
  # restart-looped (31,718 exits in /var/log/bot_army/github_bot.log on air).
  test "child_spec/1 exists, so the supervisor can start it by module" do
    assert %{
             id: DocsSearchResponder,
             start: {DocsSearchResponder, :start_link, [[repo_path: "/tmp/none"]]}
           } = DocsSearchResponder.child_spec(repo_path: "/tmp/none")
  end

  test "the spec keeps the module as the child id, so a restart replaces one child" do
    spec = DocsSearchResponder.child_spec(repo_path: "/tmp/none")
    assert spec.id == DocsSearchResponder
  end
end
