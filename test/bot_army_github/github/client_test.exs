defmodule BotArmyGithub.GitHub.ClientTest do
  # Not async: these mutate the OS environment, which is process-global.
  use ExUnit.Case, async: false

  alias BotArmyGitHub.GitHub.Client

  setup do
    previous = System.get_env("GITHUB_TOKEN")
    on_exit(fn -> restore(previous) end)
    :ok
  end

  defp restore(nil), do: System.delete_env("GITHUB_TOKEN")
  defp restore(value), do: System.put_env("GITHUB_TOKEN", value)

  test "token_configured?/0 is false when the variable is unset" do
    System.delete_env("GITHUB_TOKEN")
    refute Client.token_configured?()
  end

  test "token_configured?/0 is false for an empty string" do
    System.put_env("GITHUB_TOKEN", "")
    refute Client.token_configured?()
  end

  test "token_configured?/0 is true when a token reaches the process" do
    System.put_env("GITHUB_TOKEN", "ghp_test")
    assert Client.token_configured?()
  end
end
