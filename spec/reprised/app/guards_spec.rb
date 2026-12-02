# frozen_string_literal: true

RSpec.describe "Guards" do
  it "runs after the before filters and before the body, seeing what the filters set" do
    mock_app do
      before { @level = params[:level].to_i }
      guard(:level) { |minimum| halt(401, "denied") if @level < minimum }
      get("/admin", level: 2) { "admin" }
    end

    get "/admin?level=3"
    expect(body).to eq("admin")

    get "/admin?level=1"
    expect([status, body]).to eq([401, "denied"])
  end

  it "doesn't decide which route answers" do
    ran = []
    mock_app do
      guard(:level) { |_| ran << :guard }
      get("/movie/:id", provides: :json, level: 1) { "json" }
      get("/movie/:id") { "html" }
    end

    get "/movie/1", {}, { "HTTP_ACCEPT" => "text/html" }

    expect([body, ran]).to eq(["html", []])
  end

  it "runs for each route the request reaches, one passed to included" do
    mock_app do
      guard(:level) { |minimum| halt(401) if params[:level].to_i < minimum }
      get("/movie/:id") { pass }
      get("/movie/new", level: 1) { "new movie" }
    end

    get "/movie/new"

    expect(status).to eq(401)
  end

  it "runs a route's guards in the order they were defined, whatever order the route gives them in" do
    settings = Class.new(Reprised::Controller) do
      route_defaults level: 1
      get("/settings/beta", flag: :beta) { "beta" }
    end
    mock_app do
      guard(:flag) { |name| halt(404, "hidden") unless params[name] }
      guard(:level) { |minimum| halt(401, "denied") if params[:level].to_i < minimum }
      get("/new", level: 1, flag: :beta) { "new" }
      mount settings
    end

    get "/new"
    expect([status, body]).to eq([404, "hidden"])
    get "/settings/beta"
    expect([status, body]).to eq([404, "hidden"])
    get "/settings/beta?beta=1"
    expect([status, body]).to eq([401, "denied"])
  end

  it "sends what it raises to the error handlers" do
    denied = Class.new(StandardError)
    mock_app do
      guard(:signed_in) { |_| raise denied unless params[:user] }
      error(denied) { halt(403, "sign in") }
      get("/settings", signed_in: true) { "settings" }
    end

    get "/settings"

    expect([status, body]).to eq([403, "sign in"])
  end

  it "ignores what it returns" do
    mock_app do
      guard(:nothing) { |_| false }
      get("/", nothing: true) { "body" }
    end

    get "/"

    expect(body).to eq("body")
  end

  it "can be used by a controller's routes and keeps the option in the route's options" do
    movies = Class.new(Reprised::Controller) { get("/movie/new", level: 2) { route.options[:level].to_s } }
    mock_app do
      guard(:level) { |minimum| halt(401) if params[:level].to_i < minimum }
      mount movies
    end

    get "/movie/new?level=2"
    expect(body).to eq("2")
    get "/movie/new"
    expect(status).to eq(401)
  end

  it "rejects a value it doesn't take when the app is finalized" do
    mock_app do
      guard(:privilege, values: [:user, :admin]) { |_| nil }
      get("/", privilege: :editor) { "" }
    end

    expect { app.finalize! }.to raise_error(ArgumentError, /privilege: takes one of :user, :admin, not :editor \(GET \/\)/)
  end

  it "can't be a filter's option" do
    mock_app do
      guard(:level) { |_| nil }
      before("/admin", level: 2) { nil }
    end

    expect { app.finalize! }.to raise_error(ArgumentError, /level: is a guard, which only a route can take/)
  end
end
