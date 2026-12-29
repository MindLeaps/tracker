class DashboardLearning
  def initialize(rows:, week:)
    @rows = rows
    @week = week
  end

  def declines
    candidates = @rows.group_by { |row| row.values_at(:student_id, :group_id, :subject_id, :skill_id) }.values.filter_map do |rows|
      evidence = rows.sort_by { |row| -row[:position] }
      next unless evidence.size == 3 && @week.cover?(evidence.last[:lesson_date])
      next unless evidence.pluck(:mark).each_cons(2).all? { |earlier, later| earlier > later }

      evidence.last.merge(change: evidence.first[:mark] - evidence.last[:mark], evidence:)
    end
    candidates.sort_by { |row| [-row[:change], -row[:lesson_date].jd, row[:student_id], row[:skill_id]] }
              .uniq { |row| row[:student_id] }.first(2)
  end
end
