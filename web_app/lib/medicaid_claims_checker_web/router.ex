defmodule MedicaidClaimsCheckerWeb.Router do
  use MedicaidClaimsCheckerWeb, :router

  import MedicaidClaimsCheckerWeb.UserAuth

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {MedicaidClaimsCheckerWeb.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
    plug(:fetch_current_scope_for_user)
  end

  pipeline :api do
    plug(:accepts, ["json"])
  end

  scope "/", MedicaidClaimsCheckerWeb do
    pipe_through([:browser, :require_authenticated_user])

    live_session :require_authenticated,
      on_mount: [{MedicaidClaimsCheckerWeb.UserAuth, :require_authenticated}] do
      live("/", FetchSourceLive.Index, :index)
      live("/rules", RuleLive.Index, :index)
      live("/claims/:id", ClaimLive.Show, :show)
      live("/review", ReviewLive.Index, :index)
    end

    # Printable; leaves out member names and IDs (ClaimReportController).
    get("/claims/:id/report", ClaimReportController, :show)
    # The decisions report, as CSV (DecisionsExportController).
    get("/reviews/decisions.csv", DecisionsExportController, :show)
  end

  scope "/admin", MedicaidClaimsCheckerWeb do
    pipe_through([:browser, :require_authenticated_user, :require_admin])

    live_session :require_admin,
      on_mount: [{MedicaidClaimsCheckerWeb.UserAuth, :require_admin}] do
      live("/", AdminLive, :index)
    end
  end

  # API routes
  scope "/api", MedicaidClaimsCheckerWeb do
    pipe_through(:api)
    get("/health", HealthController, :health)
  end

  scope "/api", MedicaidClaimsCheckerWeb do
    pipe_through([:api, :require_rule_engine_secret])
    get("/fetch-config", FetchConfigController, :index)
  end

  # Phoenix LiveDashboard (system monitor), development only, for admins:
  # the plugs check the first page load, on_mount every LiveView mount.
  if Application.compile_env(:medicaid_claims_checker, :dev_routes) do
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through([:browser, :require_authenticated_user, :require_admin])

      live_dashboard("/dashboard",
        metrics: MedicaidClaimsCheckerWeb.Telemetry,
        additional_pages: [back_to_admin: MedicaidClaimsCheckerWeb.DevDashboard.BackToAdminPage],
        on_mount: [{MedicaidClaimsCheckerWeb.UserAuth, :require_admin}]
      )
    end
  end

  ## Authentication routes

  scope "/", MedicaidClaimsCheckerWeb do
    pipe_through [:browser, :redirect_if_user_is_authenticated]

    get "/users/register", UserRegistrationController, :new
    post "/users/register", UserRegistrationController, :create
  end

  scope "/", MedicaidClaimsCheckerWeb do
    pipe_through [:browser, :require_authenticated_user]

    get "/users/settings", UserSettingsController, :edit
    put "/users/settings", UserSettingsController, :update
  end

  scope "/", MedicaidClaimsCheckerWeb do
    pipe_through [:browser]

    get "/users/log-in", UserSessionController, :new
    get "/users/set-password/:token", UserPasswordSetupController, :edit
    put "/users/set-password/:token", UserPasswordSetupController, :update
    post "/users/log-in", UserSessionController, :create
    delete "/users/log-out", UserSessionController, :delete
  end
end
