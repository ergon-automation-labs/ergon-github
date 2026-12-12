defmodule BotArmyGithub.Repo.Migrations.CreateHeartbeats do
  use Ecto.Migration

  # `bot_army_library_runtime` upserts one `heartbeats` row per system.health
  # publish through Personality.Repo, which resolves to this bot's Repo. Found
  # 2026-12-12 in /var/log/bot_army/github.log:
  #
  #   [Personality] Heartbeat persistence failed service=github
  #   %Postgrex.Error ... undefined_table, message: "relation \"heartbeats\" does not exist"
  #
  # Fifteen bot repos ship this migration; github_bot was one of the ones that
  # did not, and nobody saw the warning because the bot had been crash-looping.
  def change do
    create_if_not_exists table(:heartbeats, primary_key: false) do
      add(:id, :uuid, primary_key: true)
      add(:bot_id, :string, null: false)
      add(:service, :string, null: false)
      add(:tenant_id, :uuid, null: false)
      add(:source, :string)
      add(:status, :string, null: false)
      add(:uptime_seconds, :integer)
      add(:last_event_age_ms, :integer)
      add(:sequence, :integer)
      add(:payload, :jsonb)
      add(:recorded_at, :utc_datetime)

      timestamps(type: :utc_datetime)
    end

    create_if_not_exists(unique_index(:heartbeats, [:service, :tenant_id]))
    create_if_not_exists(index(:heartbeats, [:bot_id]))
    create_if_not_exists(index(:heartbeats, [:tenant_id]))
    create_if_not_exists(index(:heartbeats, [:service]))
  end
end
