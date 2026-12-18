class DashboardPolicy < ApplicationPolicy
  def show?
    user.present?
  end

  alias overview? show?

  def ask?
    user.present? && !user.read_only?
  end
end
