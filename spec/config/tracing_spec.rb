require "rails_helper"
require "open3"

# Tracing (DESIGN.md §15, ADR-0039).
RSpec.describe "tracing" do
  it "is absent without an OTLP endpoint: the gems are not even loaded" do
    expect(BobaGals::Tracing).not_to be_enabled
    expect(defined?(OpenTelemetry::SDK)).to be_nil
  end

  context "with an OTLP endpoint" do
    # One process for the whole group, because it boots Rails. The endpoint refuses connections, so
    # this is also the case of a backend that is down.
    before(:all) do
      env = { "OTEL_EXPORTER_OTLP_ENDPOINT" => "http://127.0.0.1:9", "RAILS_ENV" => "test" }
      output, status = Open3.capture2e(env, RbConfig.ruby, Rails.root.join("spec/config/tracing_probe.rb").to_s)
      line = output.lines.find { |l| l.start_with?("PROBE ") }
      raise "probe failed (#{status}):\n#{output.last(4000)}" unless line

      @raw = line
      @probe = JSON.parse(line.delete_prefix("PROBE "))
    end

    let(:phone) { "5555550123" }

    it "follows a request through Postgres and Redis in one trace" do
      spans = @probe["order"]
      server = spans.find { |s| s["kind"] == "server" }

      expect(@probe["order_status"]).to eq(201)
      expect(server["name"]).to eq("POST /api/v1/orders")
      expect(server["attributes"]).to include("http.route" => "/api/v1/orders")
      expect(spans.map { |s| s["attributes"]["db.system"] }).to include("postgresql", "redis")
      expect(spans.map { |s| s["trace"] }.uniq.size).to eq(1)
    end

    it "puts the trace id on the request's log lines" do
      trace = @probe["order"].first["trace"]

      expect(@probe["log"]).to match(%r{\[trace_id=#{trace}\] Started POST "/api/v1/orders"})
    end

    it "does not trace the scrape, the probes or the websocket" do
      expect(@probe["untraced"]).to eq([])
    end

    it "does not start a trace at a query or a Redis command" do
      expect(@probe["no_request"]).to eq([])
    end

    it "has a job continue the trace of the request that enqueued it" do
      expect(@probe["sidekiq"]).to include("propagation_style" => "child", "span_naming" => "job_class")
    end

    # §13.5. The two `quoted` facts are the reason the rule exists: if a library stops quoting
    # values, these examples stop proving anything.
    it "keeps customer_phone out of the span of a row Postgres refused" do
      failed = @probe["refused_row"].select { |s| s["error"] }

      expect(@probe["postgres_quoted_the_phone"]).to be(true)
      expect(failed).not_to be_empty
      event = failed.first["events"].find { |e| e["name"] == "exception" }
      expect(event["attributes"].keys).to contain_exactly("exception.type", "exception.stacktrace")
      expect(event["attributes"]["exception.stacktrace"]).to include("tracing_probe.rb")
    end

    it "keeps customer_phone out of the span of a command Redis refused" do
      expect(@probe["redis_quoted_the_phone"]).to be(true)
      expect(@probe["redis_error"].select { |s| s["error"] }.map { |s| s["status"] }).to all(eq(""))
    end

    it "keeps customer_phone out of every span" do
      %w[order filtered_query refused_row redis_error].each do |step|
        expect(@probe[step]).not_to be_empty
        expect(@probe[step].to_json).not_to include(phone), "#{step} leaked it"
      end
    end
  end
end
