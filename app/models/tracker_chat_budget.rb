class TrackerChatBudget < ApplicationRecord
  class Exhausted < StandardError; end
  class InvalidLimit < StandardError; end

  def self.limit
    value = ENV.fetch('TRACKER_CHAT_MONTHLY_LIMIT_USD', '5.00')
    raise InvalidLimit unless /\A\d{1,6}(?:\.\d{1,2})?\z/.match?(value)

    # Stop at 90% of the configured monthly USD limit.
    (BigDecimal(value) * 900_000).to_i
  end

  def self.reserve!(maximum_cost)
    budget = create_or_find_by!(month: current_month)
    budget.with_lock do
      raise Exhausted if budget.used_microusd + maximum_cost > limit

      budget.update!(used_microusd: budget.used_microusd + maximum_cost)
    end
    budget
  end

  def self.ensure_available!(minimum_cost)
    used = where(month: current_month).pick(:used_microusd) || 0
    raise Exhausted if used + minimum_cost > limit
  end

  def self.current_month
    Time.now.utc.to_date.beginning_of_month
  end

  def settle!(reserved, actual)
    with_lock do
      update!(used_microusd: used_microusd - reserved + actual)
    end
  end
end
