# Distributed tracing (DESIGN.md §15, ADR-0039). Off unless OTEL_EXPORTER_OTLP_ENDPOINT is set:
# the gems are `require: false`, so without it nothing here is loaded or patched.
module BobaGals
  # What this app adds to stock OpenTelemetry: what a span may hold (§13.5), which work is worth
  # a trace of its own, and the trace id on log lines.
  module Tracing
    # Paths whose requests are never traced (§15): the metrics scrape and the kubelet's probes.
    UNTRACED_PATHS = %w[/metrics /up /readyz].freeze

    module_function

    # @return [Boolean] whether an OTLP endpoint is configured
    def enabled? = ENV["OTEL_EXPORTER_OTLP_ENDPOINT"].present?

    # @param env [Hash] a Rack environment
    # @return [Boolean] whether to leave the request out. `/cable` is one request per shift, so
    #   its span would read as an hours-long request (§9.2).
    def untraced?(env)
      path = env["PATH_INFO"].to_s
      UNTRACED_PATHS.include?(path) || path == "/cable" || path.start_with?("/cable/")
    end

    # @return [String, nil] `trace_id=<32 hex digits>` for the work in progress, if it is traced
    def log_tag
      context = OpenTelemetry::Trace.current_span.context
      "trace_id=#{context.hex_trace_id}" if context.valid?
    end

    # Installs the instrumentation and starts exporting in the background.
    # @return [void]
    def install
      require "opentelemetry-sdk"
      require "opentelemetry-exporter-otlp"
      require "opentelemetry-instrumentation-action_pack"
      require "opentelemetry-instrumentation-pg"
      require "opentelemetry-instrumentation-redis"
      require "opentelemetry-instrumentation-sidekiq"

      OpenTelemetry::SDK::Trace::Span.prepend(ErrorsWithoutMessages)
      OpenTelemetry::SDK.configure do |c|
        c.logger = Rails.logger
        c.service_name = ENV.fetch("OTEL_SERVICE_NAME") { Sidekiq.server? ? "boba-gals-worker" : "boba-gals-web" }
        c.use "OpenTelemetry::Instrumentation::Rack", untraced_requests: method(:untraced?)
        c.use "OpenTelemetry::Instrumentation::ActionPack"
        c.use "OpenTelemetry::Instrumentation::PG", db_statement: :obfuscate
        c.use "OpenTelemetry::Instrumentation::Redis", db_statement: :obfuscate
        c.use "OpenTelemetry::Instrumentation::Sidekiq", propagation_style: :child, span_naming: :job_class
      end
      OpenTelemetry.tracer_provider.sampler =
        OpenTelemetry::SDK::Trace::Samplers.parent_based(root: OnlyRequestsAndJobs.new)

      tag_logs
    end

    # Puts the trace id on Rails' request lines and on Sidekiq's job lines.
    # @return [void]
    def tag_logs
      Rails.application.config.log_tags = Array(Rails.application.config.log_tags) + [ ->(_request) { log_tag } ]
      Sidekiq.configure_server { |config| config.server_middleware { |chain| chain.add JobLogContext } }
    end

    # Records an exception as its class and backtrace, never its message: a Postgres error quotes
    # the row it refused, `customer_phone` included (§13.5). The SDK would store the message, the
    # stacktrace with the message inside it, and for a Redis error a status that repeats it.
    module ErrorsWithoutMessages
      # @param exception [Exception]
      # @return [OpenTelemetry::SDK::Trace::Span] self
      def record_exception(exception, attributes: nil) # rubocop:disable Lint/UnusedMethodArgument
        add_event("exception", attributes: {
          "exception.type" => exception.class.to_s,
          "exception.stacktrace" => Array(exception.backtrace).join("\n")
        })
      end

      # @param status [OpenTelemetry::Trace::Status] kept without its description
      def status=(status)
        super(OpenTelemetry::Trace::Status.public_send(status.ok? ? :ok : :error)) unless status.code == OpenTelemetry::Trace::Status::UNSET
      end
    end

    # Samples a trace that starts at a request or a job, and not one that would start at a query:
    # Sidekiq polls Redis every second, and ActionCable talks to it for as long as a shift lasts.
    class OnlyRequestsAndJobs
      # @return [Boolean]
      def ==(other) = other.is_a?(self.class)

      # @return [String]
      def description = "OnlyRequestsAndJobs"

      # @return [OpenTelemetry::SDK::Trace::Samplers::Result]
      def should_sample?(kind:, **rest)
        samplers = OpenTelemetry::SDK::Trace::Samplers
        (kind == :client || kind == :internal ? samplers::ALWAYS_OFF : samplers::ALWAYS_ON).should_sample?(kind:, **rest)
      end
    end

    # Sidekiq server middleware: adds the job's trace id to the context its logger prints.
    class JobLogContext
      # @return [Object] whatever the job returns
      def call(_job, _payload, _queue)
        context = OpenTelemetry::Trace.current_span.context
        Sidekiq::Context.add(:trace_id, context.hex_trace_id) if context.valid?
        yield
      end
    end
  end
end

BobaGals::Tracing.install if BobaGals::Tracing.enabled?
