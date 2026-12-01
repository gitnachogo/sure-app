require "test_helper"

class InvestmentStatement::GainsSeriesTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @statement = InvestmentStatement.new(@family, user: nil)
    @period = Period.custom(start_date: 3.days.ago.to_date, end_date: Date.current)
  end

  test "total and per-security gains accumulate from inception on each date" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    beta = Security.create!(ticker: "BBB", name: "Beta")

    create_trade_for(account: account, security: alpha, qty: 10, price: 100, date: 10.days.ago.to_date)
    create_trade_for(account: account, security: beta, qty: 5, price: 200, date: 10.days.ago.to_date)
    create_trade_for(account: account, security: beta, qty: -5, price: 240, date: 2.days.ago.to_date)

    set_balance(account, 4.days.ago.to_date, flows: 150)
    set_balance(account, 3.days.ago.to_date, flows: 50)
    set_balance(account, 2.days.ago.to_date, flows: 100)
    set_balance(account, 1.day.ago.to_date, flows: 50)
    set_balance(account, Date.current, flows: 50)

    set_holding(account, alpha, date: 3.days.ago.to_date, qty: 10, amount: 1100)
    set_holding(account, alpha, date: 2.days.ago.to_date, qty: 10, amount: 1100)
    set_holding(account, alpha, date: 1.day.ago.to_date, qty: 10, amount: 1150)
    set_holding(account, alpha, date: Date.current, qty: 10, amount: 1200)
    set_holding(account, beta, date: 3.days.ago.to_date, qty: 5, amount: 1100)

    total = @statement.gains_series(period: @period)
    assert_equal [ 200, 300, 350, 400 ], total.values.map { |v| v.value.amount.to_f }
    assert_equal 400, total.trend.current.amount.to_f

    lines = @statement.security_gains_series(period: @period, security_ids: [ alpha.id, beta.id ])
    assert_equal [ "Alpha", "Beta" ], lines.map(&:name)
    assert_equal [ 100, 100, 150, 200 ], lines[0].series.values.map { |v| v.value.amount.to_f }
    assert_equal [ 100, 200, 200, 200 ], lines[1].series.values.map { |v| v.value.amount.to_f }

    lines.first.series.values.zip(lines.last.series.values).each_with_index do |(a, b), i|
      assert_in_delta total.values[i].value.amount.to_f, a.value.amount.to_f + b.value.amount.to_f, 0.01
    end
  end

  test "gains_series is nil for a family without investment accounts" do
    assert_nil @statement.gains_series(period: @period)
  end

  test "flows in a foreign currency are converted at the day's rate" do
    account = create_investment_account(balance: 0, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    set_balance(account, Date.current, flows: 100, currency: "EUR")

    total = @statement.gains_series(period: @period)
    assert_in_delta 110, total.values.last.value.amount.to_f, 0.01
  end

  test "a provider-only holding counts its gain against the cost basis, and nothing without one" do
    account = create_investment_account(balance: 0)
    with_basis = Security.create!(ticker: "CCC", name: "Gamma")
    without_basis = Security.create!(ticker: "DDD", name: "Delta")

    Holding.create!(account: account, security: with_basis, date: Date.current, qty: 10, price: 100,
                    amount: 1000, currency: "USD", cost_basis: 90)
    Holding.create!(account: account, security: without_basis, date: Date.current, qty: 10, price: 100,
                    amount: 1000, currency: "USD", cost_basis: nil)

    lines = @statement.security_gains_series(period: @period, security_ids: [ with_basis.id, without_basis.id ])
    gains = lines.to_h { |line| [ line.security, line.series.values.last.value.amount.to_f ] }
    assert_in_delta 100, gains[with_basis], 0.01
    assert_in_delta 0, gains[without_basis], 0.01
  end

  test "gains_security_options excludes cash and foreign securities and orders by name" do
    account = create_investment_account(balance: 0)
    zeta = Security.create!(ticker: "ZZZ", name: "Zeta")
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    cash = Security.create!(ticker: "CASH-GAINS-TEST", name: "Cash", kind: "cash")
    foreign = Security.create!(ticker: "FRN", name: "Foreign")

    [ zeta, alpha, cash ].each do |security|
      Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 1, amount: 1, currency: "USD")
    end

    other_account = families(:dylan_family).accounts.create!(
      name: "Other #{SecureRandom.hex(3)}", balance: 0, currency: "USD", accountable: Investment.new
    )
    Holding.create!(account: other_account, security: foreign, date: Date.current, qty: 1, price: 1, amount: 1, currency: "USD")

    assert_equal [ alpha, zeta ], @statement.gains_security_options
  end

  test "gains_selected_security_ids drops unknown, blank and foreign ids" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    Holding.create!(account: account, security: alpha, date: Date.current, qty: 1, price: 1, amount: 1, currency: "USD")

    foreign = Security.create!(ticker: "FRN", name: "Foreign")
    other_account = families(:dylan_family).accounts.create!(
      name: "Other #{SecureRandom.hex(3)}", balance: 0, currency: "USD", accountable: Investment.new
    )
    Holding.create!(account: other_account, security: foreign, date: Date.current, qty: 1, price: 1, amount: 1, currency: "USD")

    selected = @statement.gains_selected_security_ids([ "", SecureRandom.uuid, foreign.id, alpha.id ])
    assert_equal [ alpha.id.to_s ], selected
  end

  test "security_gains_series ignores ids that are not options" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    Holding.create!(account: account, security: alpha, date: Date.current, qty: 1, price: 1, amount: 1, currency: "USD")

    lines = @statement.security_gains_series(period: @period, security_ids: [ SecureRandom.uuid, alpha.id ])
    assert_equal [ "Alpha" ], lines.map(&:name)
  end

  private
    def create_investment_account(balance:, cash_balance: 0, currency: "USD")
      @family.accounts.create!(
        name: "Investment #{SecureRandom.hex(3)}",
        balance: balance,
        cash_balance: cash_balance,
        currency: currency,
        accountable: Investment.new
      )
    end

    def create_trade_for(account:, security:, qty:, price:, date: Date.current)
      account.entries.create!(
        name: "Trade #{SecureRandom.hex(3)}",
        amount: qty * price,
        date: date,
        currency: account.currency,
        entryable: Trade.new(
          security: security,
          qty: qty,
          price: price,
          currency: account.currency
        )
      )
    end

    # Tolerates an existing row for the date, since the unique index is on (account, date, currency).
    def set_balance(account, date, flows:, currency: account.currency)
      row = account.balances.find_or_initialize_by(date: date, currency: currency)
      row.update!(balance: 10_000, net_market_flows: flows)
    end

    def set_holding(account, security, date:, qty:, amount:)
      Holding.create!(
        account: account, security: security, date: date,
        qty: qty, price: amount / qty, amount: amount, currency: account.currency
      )
    end
end
