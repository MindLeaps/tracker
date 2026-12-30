class DashboardLearning
  def initialize(rows:, week:)
    @rows = rows
    @week = week
  end

  def declines
    series = @rows.group_by { |row| row.values_at(:student_id, :group_id, :subject_id, :skill_id) }
    candidates = series.values.filter_map { |rows| decline(rows) }
    candidates.sort_by { |row| [-row[:change], -row[:lesson_date].jd, row[:student_id], row[:skill_id]] }
              .uniq { |row| row[:student_id] }.first(2)
  end

  private

  def decline(rows)
    evidence = rows.sort_by { |row| -row[:position] }
    return unless evidence.size == 3 && @week.cover?(evidence.last[:lesson_date])
    return unless evidence.pluck(:mark).each_cons(2).all? { |earlier, later| earlier > later }

    evidence.last.merge(change: evidence.first[:mark] - evidence.last[:mark], evidence:)
  end
end
