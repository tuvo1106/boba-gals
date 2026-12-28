# Run by spec/config/tracing_spec.rb in a process of its own, with tracing on: installing the
# instrumentation patches the pg, redis and sidekiq gems for good, which the suite must not inherit.
# Prints one JSON object with the spans each step produced.
require_relative "../../config/environment"
require "rack/test"

PHONE = "+15555550123".freeze

EXPORTER = OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new
OpenTelemetry.tracer_provider.add_span_processor(OpenTelemetry::SDK::Trace::Export::SimpleSpanProcessor.new(EXPORTER))

# @return [Array<Hash>] the spans finished while the block ran, everything they hold included
def spans
  EXPORTER.reset
  yield
  EXPORTER.finished_spans.map do |s|
    { name: s.name, kind: s.kind, trace: s.hex_trace_id, parent: s.hex_parent_span_id, id: s.hex_span_id,
      attributes: s.attributes, status: s.status.description, error: !s.status.ok?,
      events: s.events.to_a.map { |e| { name: e.name, attributes: e.attributes } } }
  end
end

http = Rack::Test::Session.new(Rails.application)
http.header "Host", "localhost"
log = StringIO.new
out = {}

ActiveRecord::Base.transaction do
  store = Store.create!(name: "Probe", timezone: "UTC", station_count: 1, accepting_orders: true)
  tea = store.menu_items.create!(name: "Tea", category: "milk_tea", base_prep_seconds: 40, price_cents: 500)

  Rails.logger.broadcast_to(ActiveSupport::TaggedLogging.logger(log)) if Rails.logger.respond_to?(:broadcast_to)
  out[:order] = spans do
    http.post "/api/v1/orders", { order: { source: "web", customer_first_name: "Pat", customer_phone: PHONE,
                                           items: [ { menu_item_id: tea.id, option_ids: [] } ] } }.to_json,
              "CONTENT_TYPE" => "application/json"
  end
  out[:order_status] = http.last_response.status

  out[:filtered_query] = spans { http.get "/api/v1/health?customer_phone=#{CGI.escape(PHONE)}" }
  out[:untraced] = spans { %w[/metrics /up /readyz /cable].each { |path| http.get path } }
  out[:no_request] = spans { Store.count; BobaGals::REDIS.with(&:ping) }

  tracer = OpenTelemetry.tracer_provider.tracer("probe")
  # As Postgres words it by default, so that this proves the tracing rule without ADR-0040's help.
  ActiveRecord::Base.connection.raw_connection.set_error_verbosity(PG::PQERRORS_DEFAULT)
  out[:refused_row] = spans do
    ActiveRecord::Base.transaction(requires_new: true) do
      tracer.in_span("job", kind: :consumer) do
        Order.insert!({ store_id: store.id, source: "web", status: "placed", customer_phone: PHONE, business_date: Date.current })
      end
    end
  rescue ActiveRecord::NotNullViolation => e
    out[:postgres_quoted_the_phone] = e.message.include?(PHONE)
  end
  out[:redis_error] = spans do
    tracer.in_span("job", kind: :consumer) { BobaGals::REDIS.with { |r| r.call("NOSUCH", PHONE) } }
  rescue Redis::CommandError => e
    out[:redis_quoted_the_phone] = e.message.include?(PHONE)
  end

  raise ActiveRecord::Rollback
end

out[:log] = log.string
out[:sidekiq] = OpenTelemetry::Instrumentation::Sidekiq::Instrumentation.instance.config
puts "PROBE #{out.to_json}"
