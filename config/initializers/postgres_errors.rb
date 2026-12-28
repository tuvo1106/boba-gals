module BobaGals
  # Keeps customers out of error messages (DESIGN.md §13.5, ADR-0040). When Postgres refuses a row it
  # quotes all of it, `DETAIL: Failing row contains (…)`, `customer_phone` included, and Rails logs an
  # unhandled exception's message whole. Parameter filtering never sees it: it is text by then.
  #
  # Terse messages leave the detail out where they are built, so nothing that handles the exception
  # has to remember to. It is still on the exception for whoever needs it while debugging:
  # `error.cause.result.error_field(PG::PG_DIAG_MESSAGE_DETAIL)`.
  module TersePostgresErrors
    private

    # Rails calls this for every new or reset connection.
    # @return [void]
    def configure_connection
      super
      @raw_connection.set_error_verbosity(PG::PQERRORS_TERSE)
    end
  end
end

ActiveSupport.on_load(:active_record_postgresqladapter) { prepend BobaGals::TersePostgresErrors }
