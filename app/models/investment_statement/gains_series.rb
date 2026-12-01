require "digest/md5"

# Cumulative investment gains for the dashboard widget. Gains are measured
# from inception, not from the period start, and are converted to the family
# currency on each day's rate, so every point is comparable with the others.
#
# A security's gain on a date is what its holdings are worth that day, less
# what was paid for them up to that day. Trades with no quantity (dividends,
# interest) are not payments for a position. Summed over securities, the lines
# add up to the total, which is built from the balances' market flows.
class InvestmentStatement::GainsSeries
  # One security's line in the chart: its series and the color it is drawn in.
  Line = Struct.new(:security, :color, :series, keyword_init: true) do
    def name
      security.name.presence || security.ticker
    end
  end

  # Everything the dashboard widget renders for one selection (see #widget).
  Widget = Struct.new(:options, :selected_ids, :total, :lines, :chart_data, :headline, :chart_key, keyword_init: true)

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

  # What the dashboard widget shows for `selected_ids`. With no valid selection
  # that is the total, headlined by its last value. With one, it is a line per
  # selected security, headlined by the sum of their last values. Ids that are
  # not options are ignored.
  def widget(selected_ids)
    wanted = Array(selected_ids).map(&:to_s)
    selected = security_options.map { |security| security.id.to_s }.select { |id| wanted.include?(id) }
    selected_lines = lines(selected)
    series = selected.empty? ? total : nil

    headline = if selected.empty?
      series&.values&.last&.value
    elsif selected_lines.any?
      selected_lines.sum(Money.new(0, family.currency)) { |line| line.series.values.last.value }
    end

    Widget.new(
      options: security_options,
      selected_ids: selected,
      total: series,
      lines: selected_lines,
      chart_data: selected_lines.any? ? chart_data(selected_lines) : nil,
      headline: headline,
      chart_key: Digest::MD5.hexdigest(selected.join(","))[0, 8]
    )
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

    granularity = period.interval == "1 month" ? "month" : "day"

    { granularity: granularity, currency: family.currency, series: series }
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

    # Each grid date's cumulative flows. Flows on a date are added as a
    # running sum over all dates; the grid dates are then kept.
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
        ),
        steps AS (
          SELECT date, amount FROM flows
          UNION ALL
          SELECT date, 0 FROM dates
        ),
        running AS (
          SELECT date, COALESCE(SUM(amount) OVER (ORDER BY date), 0) AS gain
          FROM steps
        )
        SELECT DISTINCT ON (date) date, gain
        FROM running
        WHERE date IN (SELECT date FROM dates)
        ORDER BY date
      SQL
    end

    # Per security and grid date: the holdings' value that day, less the cost of
    # the trades with a quantity up to that day. Holdings count only on the day
    # they are recorded, so a position that is gone is worth nothing.
    def security_sql
      <<~SQL.squish
        WITH dates AS (
          SELECT generate_series(DATE :start_date, DATE :end_date, :interval::interval)::date AS date
          UNION DISTINCT
          SELECT :end_date::date
        ),
        grid AS (
          SELECT s.security_id, d.date
          FROM dates d
          CROSS JOIN (SELECT unnest(ARRAY[:security_ids]::uuid[]) AS security_id) s
        ),
        held AS (
          SELECT h.security_id, h.date,
                 SUM(h.amount * #{ExchangeRate.rate_sql(from: "h.currency", to: ":currency", on: "h.date")}) AS held_value
          FROM holdings h
          WHERE h.account_id IN (:account_ids)
            AND h.security_id IN (:security_ids)
            AND h.date IN (SELECT date FROM dates)
          GROUP BY h.security_id, h.date
        ),
        paid AS (
          SELECT t.security_id, e.date,
                 SUM(e.amount * #{ExchangeRate.rate_sql(from: "e.currency", to: ":currency", on: "e.date")}) AS amount
          FROM entries e
          JOIN trades t ON t.id = e.entryable_id
          WHERE e.entryable_type = 'Trade' AND t.qty <> 0
            AND e.account_id IN (:account_ids)
            AND t.security_id IN (:security_ids)
            AND e.date <= :end_date
          GROUP BY t.security_id, e.date
        ),
        steps AS (
          SELECT security_id, date, amount FROM paid
          UNION ALL
          SELECT security_id, date, 0 FROM grid
        ),
        running AS (
          SELECT security_id, date,
                 COALESCE(SUM(amount) OVER (PARTITION BY security_id ORDER BY date), 0) AS invested
          FROM steps
        )
        SELECT DISTINCT ON (r.security_id, r.date) r.security_id, r.date,
               COALESCE(held.held_value, 0) - r.invested AS gain
        FROM running r
        LEFT JOIN held ON held.security_id = r.security_id AND held.date = r.date
        WHERE r.date IN (SELECT date FROM dates)
        ORDER BY r.security_id, r.date
      SQL
    end
end
