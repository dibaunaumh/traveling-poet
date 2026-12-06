defmodule TravelingPoet.Accounts.User do
  use Ecto.Schema
  import Ecto.Changeset

  schema "users" do
    field :email, :string
    field :name, :string
    field :avatar_url, :string
    field :is_admin, :boolean, default: false

    # Multi-provider identity: at least one of these must be present.
    field :google_id, :string
    field :apple_id, :string
    # Only ever used to revoke the grant on account deletion (see Apple)
    field :apple_refresh_token, :string
    # Agreed, inside the iOS app, to third-party AI (AiConsentController)
    field :ai_consent_at, :utc_datetime

    field :onboarding_completed, :boolean, default: false
    field :onboarding_step, :string
    # Stamped (debounced) on every authenticated page load, so the admin
    # report can tell "quiet but here" from "gone".
    field :last_seen_at, :utc_datetime
    # the last time they opened their own trip guide (Guide.PlaceDrawings)
    field :guide_seen_at, :utc_datetime

    field :telegram_chat_id, :integer
    field :telegram_username, :string
    field :telegram_paired_at, :utc_datetime
    field :telegram_pair_token, :string
    field :telegram_pair_token_expires_at, :utc_datetime

    # Sprite/agent fields (same names as alice-in-goals so the ported
    # GatewaySocket stack and Provisioner work unchanged)
    field :sprite_name, :string
    field :sprite_url, :string
    field :gateway_token, :string
    field :agent_api_token, :string
    field :ai_provider, :string, default: "openrouter"
    field :agent_name, :string
    field :sprite_provisioned, :boolean, default: false
    field :device_public_key, :binary
    field :device_private_key, :binary
    field :openclaw_version, :string
    field :agent_onboarded_at, :utc_datetime

    field :daily_budget_cents, :integer, default: 100
    field :quota_exempt, :boolean, default: false
    # reading time on their own journal, for the taste profile (Reading)
    field :reading_signals, :boolean, default: true
    # the daily page email (Email.Notifier); off from Settings or the email's link
    field :email_notify, :boolean, default: true
    # that email carries the whole page, words and drawings (card-124)
    field :email_full_page, :boolean, default: false
    # "Near you" (card-71): the poet's weekly picks near home; on by default,
    # and only ever used once a home is set
    field :near_home, :boolean, default: true
    # The interface and the poet's writing language, one setting (dec-008;
    # TravelingPoet.Locale)
    field :locale, :string, default: "en"
    # The private link to their Saved list (card-93); nil when not shared.
    field :saved_share_token, :string

    # Credits (milli-credits; see TravelingPoet.Credits)
    field :credits_balance, :integer, default: 0
    field :low_credits_notified_at, :utc_datetime

    # The Google grant (one per account, shared by every Google feature; see
    # TravelingPoet.GoogleAuth) and the feature scopes it carries
    field :google_refresh_token, :string
    field :google_access_token, :string
    field :google_token_expires_at, :utc_datetime
    field :google_scopes, {:array, :string}, default: []

    # Google Drive (drive.file), for saving the book's PDF
    field :drive_connected_at, :utc_datetime
    field :drive_folder_id, :string

    # Google Calendar (calendar.events.readonly), read for upcoming trips,
    # and the home the companion sets out from (a trip is time far from it)
    field :calendar_connected_at, :utc_datetime
    field :calendar_synced_at, :utc_datetime
    field :calendar_error, :string
    field :home_place_name, :string
    field :home_lat, :float
    field :home_lng, :float
    field :home_country_code, :string
    # card-78: where the reader's device last said they are (coarse, only
    # with `away_aware` on), so Near you can look around them when away
    field :away_aware, :boolean, default: false
    field :here_lat, :float
    field :here_lng, :float
    field :here_place_name, :string
    field :here_at, :utc_datetime
    # Where the calendar puts the reader today (a trip city), set by each
    # calendar sync; nil when no trip is on
    field :trip_here_name, :string
    field :trip_here_lat, :float
    field :trip_here_lng, :float
    field :trip_here_until, :date

    # Referral credits (card-126; TravelingPoet.Referrals): this reader's
    # invite code, who invited them, and when they last waved off the
    # invite under a fresh page
    field :referral_code, :string
    belongs_to :referred_by, __MODULE__
    field :invite_prompt_dismissed_at, :utc_datetime
    # The week of picks near home whose journal card the reader closed
    field :near_home_card_hidden_week, :date
    # When they last said "Not now" to the recommend question (card-137)
    field :nps_prompt_dismissed_at, :utc_datetime
    # Local voices (card-10, dec-020): poets visiting their home city may
    # ask them for tips, credited as they chose (`LocalVoices.credits/0`)
    field :local_voice, :boolean, default: false
    field :local_voice_credit, :string, default: "anonymous"

    has_one :poet, TravelingPoet.Poets.Poet

    timestamps()
  end

  @doc false
  def changeset(user, attrs) do
    user
    |> cast(attrs, [
      :email,
      :name,
      :avatar_url,
      :is_admin,
      :google_id,
      :apple_id,
      :apple_refresh_token,
      :ai_consent_at,
      :onboarding_completed,
      :reading_signals,
      :email_notify,
      :email_full_page,
      :near_home,
      :locale,
      :onboarding_step,
      :last_seen_at,
      :telegram_chat_id,
      :telegram_username,
      :telegram_paired_at,
      :telegram_pair_token,
      :telegram_pair_token_expires_at,
      :sprite_name,
      :sprite_url,
      :gateway_token,
      :agent_api_token,
      :ai_provider,
      :agent_name,
      :sprite_provisioned,
      :device_public_key,
      :device_private_key,
      :openclaw_version,
      :agent_onboarded_at,
      :daily_budget_cents,
      :quota_exempt,
      :credits_balance,
      :referral_code,
      :referred_by_id,
      :invite_prompt_dismissed_at,
      :nps_prompt_dismissed_at,
      :near_home_card_hidden_week,
      :low_credits_notified_at,
      :google_refresh_token,
      :google_access_token,
      :google_token_expires_at,
      :google_scopes,
      :drive_connected_at,
      :drive_folder_id,
      :calendar_connected_at,
      :calendar_synced_at,
      :calendar_error,
      :home_place_name,
      :home_lat,
      :home_lng,
      :home_country_code,
      :away_aware,
      :here_lat,
      :here_lng,
      :here_place_name,
      :here_at,
      :trip_here_name,
      :trip_here_lat,
      :trip_here_lng,
      :trip_here_until,
      :local_voice,
      :local_voice_credit
    ])
    |> validate_required([:email])
    |> validate_inclusion(:locale, TravelingPoet.Locale.supported())
    |> validate_inclusion(:local_voice_credit, ~w(name poet anonymous))
    |> validate_has_identity()
    |> unique_constraint(:email)
    |> unique_constraint(:google_id)
    |> unique_constraint(:apple_id)
    |> unique_constraint(:telegram_chat_id)
  end

  # A user must be reachable through at least one OAuth identity.
  defp validate_has_identity(changeset) do
    google = get_field(changeset, :google_id)
    apple = get_field(changeset, :apple_id)

    if google in [nil, ""] and apple in [nil, ""] do
      add_error(changeset, :google_id, "at least one sign-in identity is required")
    else
      changeset
    end
  end
end
