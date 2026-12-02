# frozen_string_literal: true

RSpec.describe "Route formats" do
  def parsed = JSON.parse(body)

  it "encodes what the route returns, as provides: :json would match it" do
    mock_app do
      get("/movie/:id", format: :json) { { id: params[:id].to_i, genres: [18] } }
      get("/movie/:id") { "html" }
    end

    get "/movie/550", {}, { "HTTP_ACCEPT" => "application/json" }
    expect([parsed, response_headers["content-type"]]).to eq([{ "id" => 550, "genres" => [18] }, "application/json"])

    get "/movie/550", {}, { "HTTP_ACCEPT" => "text/html" }
    expect(body).to eq("html")
  end

  it "takes an Array it returns as data, never as a [status, body] response" do
    mock_app { get("/ids", format: :json) { [5, 7] } }

    get "/ids"

    expect([status, parsed]).to eq([200, [5, 7]])
  end

  it "encodes the body it halts with, after its status" do
    mock_app do
      get("/health", format: :json) do
        halt(503, { success: false }) if params[:down]
        halt({ success: true }) if params[:early]
        { success: true }
      end
    end

    get "/health?down=1"
    expect([status, parsed]).to eq([503, { "success" => false }])
    get "/health?early=1"
    expect([status, parsed]).to eq([200, { "success" => true }])
  end

  it "sends a String as it is, and a status as a status" do
    mock_app do
      get("/encoded", format: :json) { { ok: true }.to_json }
      get("/missing", format: :json) { 404 }
    end

    get "/encoded"
    expect(parsed).to eq("ok" => true)
    get "/missing"
    expect(status).to eq(404)
  end

  it "leaves alone what its filters return, as any route's" do
    mock_app do
      before { true }
      after { false }
      get("/a", format: :json) { { a: 1 } }
    end

    get "/a"

    expect(parsed).to eq("a" => 1)
  end

  it "encodes what its error handler answers with" do
    mock_app do
      error(ArgumentError) { { error: env["reprised.error"].message } }
      get("/boom", format: :json) { raise ArgumentError, "boom" }
    end

    get "/boom"

    expect([status, parsed]).to eq([500, { "error" => "boom" }])
  end

  it "leaves a route that only provides JSON as it was" do
    mock_app { get("/plain", provides: :json) { { a: 1 }.to_json } }

    get "/plain"

    expect(parsed).to eq("a" => 1)
  end

  it "can be every route's, with route_defaults" do
    mock_app do
      route_defaults format: :json
      get("/a") { { a: 1 } }
    end

    get "/a"

    expect(parsed).to eq("a" => 1)
  end

  it "takes its format as a String too" do
    mock_app { get("/a", format: "json") { { a: 1 } } }

    get "/a"

    expect(parsed).to eq("a" => 1)
  end

  it "can't be given with provides:, or be a format it doesn't know" do
    expect { mock_app { get("/", format: :json, provides: :html) { "" } } }.to raise_error(ArgumentError, /can't take provides:/)
    expect { mock_app { get("/", format: :xml) { "" } } }.to raise_error(ArgumentError, /format: takes :json, not :xml/)
  end
end
