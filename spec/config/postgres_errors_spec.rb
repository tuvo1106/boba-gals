require "rails_helper"

# DESIGN.md §13.5: whatever logs an exception must not log a customer with it.
RSpec.describe "Postgres error messages" do
  let(:phone) { "+15555550123" }
  let(:row) { { source: "web", status: "placed", customer_phone: phone, business_date: Date.current } }

  def refusal
    ActiveRecord::Base.transaction(requires_new: true) { yield }
    raise "Postgres accepted it"
  rescue ActiveRecord::StatementInvalid => e
    e
  end

  it "name what was violated without quoting the row" do
    error = refusal { Order.insert!(row) }

    expect(error).to be_a(ActiveRecord::NotNullViolation)
    expect(error.full_message).to include("null value in column")
    expect(error.full_message).not_to include("5555550123")
    expect(error.cause.message).not_to include("5555550123")
  end

  it "stay that way after a reconnect" do
    connection = ActiveRecord::Base.connection_pool.checkout
    connection.reconnect!
    connection.execute("CREATE TEMP TABLE phones (phone text CHECK (phone = ''))")

    expect { connection.execute("INSERT INTO phones VALUES ('#{phone}')") }
      .to raise_error(ActiveRecord::CheckViolation) { |e| expect(e.message).not_to include("DETAIL") }
  ensure
    connection&.disconnect!
    ActiveRecord::Base.connection_pool.remove(connection) if connection
  end

  # The server writes its own log, and quotes the row or the statement there too. Read from the files because the
  # suite's Postgres is not the one either of them starts.
  it "are not quoted in the server's own log either" do
    %w[compose.yaml k8s/base/postgres.yaml].each do |file|
      expect(Rails.root.join(file).read).to include("log_error_verbosity=terse", "log_min_error_statement=panic"), file
    end
  end
end
