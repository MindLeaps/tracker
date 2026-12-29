class ChapterDashboard
  attr_reader :chapter, :today

  def initialize(chapter:, today: Date.current)
    @chapter = chapter
    @today = today
  end

  def week
    today.beginning_of_week..today
  end

  def lessons_recorded
    weekly_counts.values.sum
  end

  def students_graded
    eligible_grades.where(lessons: { date: week }).distinct.count(:student_id)
  end

  def group_overview
    groups.map { |group| { group:, lessons: weekly_counts.fetch(group.id, 0) } }
  end

  def declines
    DashboardLearning.new(rows: history_rows, week:).declines
  end

  private

  def groups
    @groups ||= chapter.groups.where(deleted_at: nil).order(:group_name, :id).to_a
  end

  def weekly_counts
    @weekly_counts ||= lessons.where(date: week).group(:group_id).count
  end

  def lessons
    Lesson.joins(:subject).where(group_id: groups.map(&:id), deleted_at: nil, subjects: { deleted_at: nil, organization_id: chapter.organization_id })
  end

  def eligible_grades
    Grade.joins(:student, :skill, :grade_descriptor, lesson: :subject)
         .where(deleted_at: nil, lesson_id: lessons.select(:id), students: { deleted_at: nil, organization_id: chapter.organization_id },
                skills: { deleted_at: nil }, grade_descriptors: { deleted_at: nil })
         .where(<<~SQL.squish)
           EXISTS (SELECT 1 FROM enrollments e
             WHERE e.student_id = grades.student_id AND e.group_id = lessons.group_id
               AND e.active_since <= lessons.date AND (e.inactive_since IS NULL OR e.inactive_since >= lessons.date))
         SQL
  end

  def history_rows
    @history_rows ||= Grade.connection.select_all(<<~SQL.squish).to_a.map(&:symbolize_keys)
      SELECT * FROM (#{ranked_history.to_sql}) ranked WHERE position <= 3
    SQL
  end

  def ranked_history
    eligible_grades.joins(lesson: :group).where(lessons: { date: (today - 27)..today })
                   .where(<<~SQL.squish, today: today).select(history_columns)
                     EXISTS (SELECT 1 FROM enrollments current_enrollment
                       WHERE current_enrollment.student_id = grades.student_id AND current_enrollment.group_id = lessons.group_id
                         AND current_enrollment.active_since <= :today
                         AND (current_enrollment.inactive_since IS NULL OR current_enrollment.inactive_since > :today))
                   SQL
  end

  def history_columns
    <<~SQL.squish
      grades.student_id, students.first_name, students.last_name, grades.skill_id, skills.skill_name, grades.mark,
      lessons.group_id, groups.group_name, lessons.subject_id, subjects.subject_name, lessons.date AS lesson_date,
      ROW_NUMBER() OVER (PARTITION BY grades.student_id, lessons.group_id, lessons.subject_id, grades.skill_id
        ORDER BY lessons.date DESC, lessons.id DESC, grades.id DESC) AS position
    SQL
  end
end
