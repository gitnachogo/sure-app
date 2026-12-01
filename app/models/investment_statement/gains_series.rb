# Cumulative investment gains for the dashboard widget. Gains are measured
# from inception, not from the period start, and are converted to the family
# currency on each day's rate, so every point is comparable with the others.
class InvestmentStatement::GainsSeries
  # One security's line in the chart: its series and the color it is drawn in.
  Line = Struct.new(:security, :color, :series, keyword_init: true) do
    def name
      security.name.presence || security.ticker
    end
  end

  attr_reader :family, :account_ids, :period

  def initialize(family:, account_ids:, period:)
    @family = family
    @account_ids = account_ids
    @period = period
  end

  # Securities the accounts have held or traded (standard kind only), ordered by name.
  def security_options
    return [] if account_ids.empty?

    @security_options ||= begin
      held_ids = Holding.where(account_id: account_ids).distinct.pluck(:security_id)
      traded_ids = Entry.where(entryable_type: "Trade", account_id: account_ids)
        .joins("JOIN trades ON trades.id = entries.entryable_id")
        .distinct
        .pluck("trades.security_id")

      Security.standard.where(id: held_ids | traded_ids).sort_by { |security| (security.name.presence || security.ticker).downcase }
    end
  end

  # Gains of all accounts together, or nil when there are no investment accounts.
  def total
    return nil if account_ids.empty?

    build_series(rows(total_sql))
  end

  # One line per selected security, in options order. Ids that are not
  # options are ignored.
  def lines(security_ids)
    wanted = Array(security_ids).map(&:to_s)
    selected = security_options.select { |security| wanted.include?(security.id.to_s) }
    return [] if selected.empty?

    rows_by_security = rows(security_sql, security_ids: selected.map(&:id)).group_by { |row| row.security_id.to_s }

    selected.map do |security|
      Line.new(
        security: security,
        color: Category::COLORS[security_options.index(security) % Category::COLORS.size],
        series: build_series(rows_by_security.fetch(security.id.to_s, []))
      )
    end
  end

  # Hash in the shape the multi-series-chart controller reads. Every line
  # shares the date grid, which the chart's tooltip relies on.
  def chart_data(lines)
    series = lines.map do |line|
      {
        name: line.name,
        color: line.color,
        values: line.series.values.map { |value| chart_point(value) }
      }
    end

    { granularity: "day", currency: family.currency, series: series }
  end

  private
    def rows(sql, security_ids: nil)
      binds = {
        start_date: period.start_date,
        end_date: period.end_date,
        interval: period.interval,
        currency: family.currency,
        family_id: family.id,
        account_ids: account_ids
      }
      binds[:security_ids] = security_ids if security_ids

      Balance.find_by_sql([ sql, binds ])
    end

    def chart_point(value)
      {
        date: value.date.iso8601,
        label: value.date_formatted,
        short_label: I18n.l(value.date, format: :short),
        value: value.value.amount.to_f.round(2)
      }
    end

    # rows are sorted by date, one per date of the grid, with `gain` cumulative.
    def build_series(rows)
      money = ->(amount) { Money.new(amount, family.currency) }
      points = rows.map { |row| [ row.date, row.gain.to_d ] }

      values = points.each_with_index.map do |(date, gain), i|
        previous = i.zero? ? gain : points[i - 1][1]
        Series::Value.new(
          date: date,
          date_formatted: Series.format_date(date),
          value: money.(gain),
          trend: Trend.new(current: money.(gain), previous: money.(previous), favorable_direction: "up")
        )
      end

      Series.new(
        start_date: period.start_date,
        end_date: period.end_date,
        interval: period.interval,
        values: values,
        favorable_direction: "up"
      )
    end

    def total_sql
      <<~SQL.squish
        WITH dates AS (
          SELECT generate_series(DATE :start_date, DATE :end_date, :interval::interval)::date AS date
          UNION DISTINCT
          SELECT :end_date::date
        ),
        flows AS (
          SELECT b.date,
                 SUM(b.net_market_flows * #{ExchangeRate.rate_sql(from: "b.currency", to: ":currency", on: "b.date")}) AS amount
          FROM balances b
          JOIN accounts a ON a.id = b.account_id
          WHERE a.id IN (:account_ids)
            AND a.family_id = :family_id
            AND a.status IN ('draft', 'active')
            AND b.currency = a.currency
            AND b.date <= :end_date
          GROUP BY b.date
        )
        SELECT d.date, COALESCE((SELECT SUM(f.amount) FROM flows f WHERE f.date <= d.date), 0) AS gain
        FROM dates d
        ORDER BY d.date
      SQL
    end

    def security_sql
      <<~SQL.squish
        WITH dates AS (
          SELECT generate_series(DATE :start_date, DATE :end_date, :interval::interval)::date AS date
          UNION DISTINCT
          SELECT :end_date::date
        ),
        trade_rows AS MATERIALIZED (
          SELECT e.account_id, t.security_id, e.date, t.qty,
                 t.qty * t.price * #{ExchangeRate.rate_sql(from: "e.currency", to: ":currency", on: "e.date")} AS invested
          FROM entries e
          JOIN trades t ON t.id = e.entryable_id
          WHERE e.entryable_type = 'Trade' AND e.excluded = FALSE
            AND e.account_id IN (:account_ids) AND t.security_id IN (:security_ids)
            AND e.date <= :end_date
        ),
        pairs AS (
          SELECT DISTINCT account_id, security_id FROM trade_rows
          UNION
          SELECT h.account_id, h.security_id FROM holdings h
          WHERE h.account_id IN (:account_ids) AND h.security_id IN (:security_ids)
        )
        SELECT p.security_id, d.date,
          COALESCE(SUM(
            CASE
              WHEN EXISTS (SELECT 1 FROM trade_rows x WHERE x.account_id = p.account_id AND x.security_id = p.security_id) THEN
                CASE
                  WHEN tt.n = 0 THEN 0
                  WHEN ABS(tt.qty) < 0.000001 THEN 0 - tt.invested
                  ELSE COALESCE(lh.amount * lr.rate, 0) - tt.invested
                END
              WHEN lb.cost_basis IS NOT NULL THEN (lh.amount - lb.cost_basis * lh.qty) * lr.rate
              ELSE 0
            END
          ), 0) AS gain
        FROM dates d
        CROSS JOIN pairs p
        LEFT JOIN LATERAL (
          SELECT COUNT(*) AS n, COALESCE(SUM(x.qty), 0) AS qty, COALESCE(SUM(x.invested), 0) AS invested
          FROM trade_rows x
          WHERE x.account_id = p.account_id AND x.security_id = p.security_id AND x.date <= d.date
        ) tt ON TRUE
        LEFT JOIN LATERAL (
          SELECT h.amount, h.qty, h.currency FROM holdings h
          WHERE h.account_id = p.account_id AND h.security_id = p.security_id AND h.date <= d.date
          ORDER BY h.date DESC LIMIT 1
        ) lh ON TRUE
        LEFT JOIN LATERAL (
          SELECT h.cost_basis FROM holdings h
          WHERE h.account_id = p.account_id AND h.security_id = p.security_id AND h.date <= d.date AND h.cost_basis IS NOT NULL
          ORDER BY h.date DESC LIMIT 1
        ) lb ON TRUE
        LEFT JOIN LATERAL (
          SELECT #{ExchangeRate.rate_sql(from: "lh.currency", to: ":currency", on: "d.date")} AS rate
        ) lr ON TRUE
        GROUP BY p.security_id, d.date
        ORDER BY p.security_id, d.date
      SQL
    end
end
