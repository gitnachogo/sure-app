require "digest/md5"

# Cumulative investment gains for the dashboard widget. Gains are measured
# from inception, not from the period start, and are converted to the family
# currency on each day's rate, so every point is comparable with the others.
#
# A security's gain on a date is what its holdings are worth that day, less
# what was paid for them up to that day. Trades with no quantity (dividends,
# interest) are not payments for a position. The total is the sum of the same
# per-security gains, so the lines always add up to it.
class InvestmentStatement::GainsSeries
  # One line of the chart: its name, the color it is drawn in, its series, and
  # the security it is for (nil for the total line).
  SeriesLine = Struct.new(:name, :color, :series, :security, keyword_init: true)

  # Everything the dashboard widget renders for one selection (see #widget).
  Widget = Struct.new(:options, :selected_ids, :series, :chart_data, :headline, :chart_key, keyword_init: true)

  # The total line's color: the design system's neutral secondary text token.
  TOTAL_COLOR = "var(--utility-text-secondary)".freeze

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

  # What the dashboard widget shows for `selected_ids`. Without a valid
  # selection, that is the total of all securities, headlined by its last
  # value. With one, it is the total of the selected securities, followed by a
  # line per selected security. Ids that are not options are ignored.
  def widget(selected_ids)
    wanted = Array(selected_ids).map(&:to_s)
    selected = security_options.select { |security| wanted.include?(security.id.to_s) }
    selected_id_strings = selected.map { |security| security.id.to_s }
    lines = series_lines(selected)

    Widget.new(
      options: security_options,
      selected_ids: selected_id_strings,
      series: lines,
      chart_data: lines.any? ? chart_data(lines) : nil,
      headline: lines.first&.series&.values&.last&.value,
      chart_key: Digest::MD5.hexdigest(selected_id_strings.join(","))[0, 8]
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
    # The lines of the widget for `selected` securities (options, in order). No
    # lines when there are no investment accounts or the period starts after
    # today, since there is no data to show.
    def series_lines(selected)
      return [] if account_ids.empty? || effective_end_date < period.start_date

      if selected.empty?
        [ SeriesLine.new(name: I18n.t("pages.dashboard.investment_gains.all_investments"), color: TOTAL_COLOR, series: series_of(daily_points(gains_rows)), security: nil) ]
      else
        rows = gains_rows(selected.map { |security| security.id })
        rows_by_security = rows.group_by { |row| row.security_id.to_s }

        total = SeriesLine.new(name: I18n.t("pages.dashboard.investment_gains.total"), color: TOTAL_COLOR, series: series_of(daily_points(rows)), security: nil)
        lines = selected.map do |security|
          SeriesLine.new(
            name: security.name.presence || security.ticker,
            color: Category::COLORS[security_options.index(security) % Category::COLORS.size],
            series: series_of(daily_points(rows_by_security.fetch(security.id.to_s, []))),
            security: security
          )
        end

        [ total, *lines ]
      end
    end

    # Today is the last day charted: a period that runs past it has no later data.
    def effective_end_date
      [ period.end_date, Date.current ].min
    end

    # Gain rows for the grid of the period, for every security the accounts
    # hold or trade, or only for `security_ids` when given.
    def gains_rows(security_ids = nil)
      selected = !security_ids.nil?
      binds = {
        start_date: period.start_date,
        end_date: effective_end_date,
        interval: period.interval,
        currency: family.currency,
        account_ids: account_ids
      }
      binds[:security_ids] = security_ids if selected

      Balance.find_by_sql([ gains_sql(selected: selected), binds ])
    end

    def chart_point(value)
      {
        date: value.date.iso8601,
        label: value.date_formatted,
        short_label: I18n.l(value.date, format: :short),
        value: value.value.amount.to_f.round(2)
      }
    end

    # [date, gain] for each grid date of the rows, the gains of the rows that
    # share a date added up.
    def daily_points(rows)
      rows
        .group_by(&:date)
        .sort_by(&:first)
        .map { |date, group| [ date, group.sum { |row| row.gain.to_d } ] }
    end

    # One series from [date, gain] points, sorted by date.
    def series_of(points)
      money = ->(amount) { Money.new(amount, family.currency) }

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
        end_date: effective_end_date,
        interval: period.interval,
        values: values,
        favorable_direction: "up"
      )
    end

    # Per security and grid date: the holdings' value that day, less the cost of
    # the trades with a quantity up to that day. Holdings count only on the day
    # they are recorded, so a position that is gone is worth nothing. The
    # securities are every one the accounts hold or trade, or only the ones in
    # the :security_ids bind when `selected`.
    def gains_sql(selected:)
      scope = if selected
        "SELECT unnest(ARRAY[:security_ids]::uuid[]) AS security_id"
      else
        <<~SQL.squish
          SELECT h.security_id FROM holdings h WHERE h.account_id IN (:account_ids)
          UNION
          SELECT t.security_id FROM entries e JOIN trades t ON t.id = e.entryable_id
          WHERE e.entryable_type = 'Trade' AND e.account_id IN (:account_ids)
        SQL
      end

      <<~SQL.squish
        WITH scope AS (#{scope}),
        dates AS (
          SELECT generate_series(DATE :start_date, DATE :end_date, :interval::interval)::date AS date
          UNION DISTINCT
          SELECT :end_date::date
        ),
        grid AS (
          SELECT s.security_id, d.date
          FROM dates d
          CROSS JOIN scope s
        ),
        held AS (
          SELECT h.security_id, h.date,
                 SUM(h.amount * #{ExchangeRate.rate_sql(from: "h.currency", to: ":currency", on: "h.date")}) AS held_value
          FROM holdings h
          JOIN scope s ON s.security_id = h.security_id
          WHERE h.account_id IN (:account_ids)
            AND h.date IN (SELECT date FROM dates)
          GROUP BY h.security_id, h.date
        ),
        paid AS (
          SELECT t.security_id, e.date,
                 SUM(e.amount * #{ExchangeRate.rate_sql(from: "e.currency", to: ":currency", on: "e.date")}) AS amount
          FROM entries e
          JOIN trades t ON t.id = e.entryable_id
          JOIN scope s ON s.security_id = t.security_id
          WHERE e.entryable_type = 'Trade' AND t.qty <> 0
            AND e.account_id IN (:account_ids)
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
