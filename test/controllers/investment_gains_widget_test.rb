require "test_helper"

class InvestmentGainsWidgetTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
  end

  test "defaults to one multi-series chart of all investments" do
    get root_path

    assert_response :success
    assert_select "section[data-section-key='investment_gains']"
    assert_select "#investment-gains [data-controller='multi-series-chart']"
    assert_select "#investment-gains [data-controller='time-series-chart']", count: 0
    assert_select "#investment-gains button", text: I18n.t("pages.dashboard.investment_gains.all_investments")
    assert_select "#investment-gains span.inline-flex", text: /\A\s*#{Regexp.escape(I18n.t("pages.dashboard.investment_gains.all_investments"))}/
  end

  test "filter form submits to the dashboard preferences with an empty fallback value" do
    get root_path

    form = "#investment-gains form[action='#{dashboard_preferences_path}']"
    assert_select "#{form} input[type='hidden'][name='preferences[investment_gains_security_ids][]'][value='']"
    assert_select "#{form} input[type='checkbox'][name='preferences[investment_gains_security_ids][]'][value='#{securities(:aapl).id}']"
    assert_select "#{form} input[type='checkbox'][checked]", count: 0
  end

  test "a selection charts the total and each chosen investment, and shows the summed gain in the header" do
    @user.update_dashboard_preferences({ "investment_gains_security_ids" => [ securities(:aapl).id ] })

    get root_path, params: { period: "last_30_days" }

    assert_response :success
    assert_select "#investment-gains [data-controller='multi-series-chart']"
    assert_select "#investment-gains [data-controller='time-series-chart']", count: 0
    assert_select "#investment-gains button", text: I18n.t("pages.dashboard.investment_gains.selected_investments", count: 1)
    assert_select "#investment-gains input[type='checkbox'][value='#{securities(:aapl).id}'][checked]"
    assert_select "#investment-gains li", count: 0
    assert_select "#investment-gains span.inline-flex", text: /\A\s*#{Regexp.escape(I18n.t("pages.dashboard.investment_gains.total"))}/
    assert_select "#investment-gains span.inline-flex", text: /\A\s*#{Regexp.escape(securities(:aapl).name)}/

    widget = @user.family.investment_statement(user: @user).gains_widget(
      period: Period.from_key("last_30_days"), security_ids: [ securities(:aapl).id ]
    )
    assert widget.headline, "expected the selected investment to have a headline value"
    assert_select "#investment-gains p.privacy-sensitive", text: widget.headline.format.to_s
  end

  test "a saved security outside the investment options falls back to the default chart" do
    @user.update_dashboard_preferences({ "investment_gains_security_ids" => [ securities(:msft).id ] })

    get root_path

    assert_response :success
    assert_select "#investment-gains [data-controller='multi-series-chart']"
    assert_select "#investment-gains [data-controller='time-series-chart']", count: 0
    assert_select "#investment-gains span.inline-flex", text: /\A\s*#{Regexp.escape(I18n.t("pages.dashboard.investment_gains.all_investments"))}/
  end
end
