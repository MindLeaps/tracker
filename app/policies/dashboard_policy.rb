class DashboardPolicy < ApplicationPolicy
  def show?
    user.present?
  end

  alias overview? show?

  def ask?
    user.present? && (user.global_administrator? || user.roles.exists?(name: %w[admin teacher], resource_type: 'Organization'))
  end
end
