module TrackerChat
  class ReportQuery
    KEYS = 'country, bucket, entity'.freeze
    ENROLLED = <<~SQL.squish.freeze
      EXISTS (SELECT 1 FROM enrollments WHERE enrollments.student_id = grades.student_id
        AND enrollments.group_id = lessons.group_id AND enrollments.active_since <= lessons.date
        AND (enrollments.inactive_since IS NULL OR enrollments.inactive_since >= lessons.date))
    SQL

    attr_reader :scope, :connection

    delegate :question, :period, :selected_countries, to: :scope

    def initialize(scope, connection)
      @scope = scope
      @connection = connection
    end

    def to_sql
      measures = ReportMeasures.new(self)
      ranking = ReportRanking.new(question, connection)
      parts = [source_sql, measures.growth_sql, attendance_sql, measures.lesson_counts_sql,
               measures.student_metrics_sql, measures.aggregate_sql, measures.published_sql, ranking.ranking_sql]
      "WITH #{parts.compact.join(",\n")} #{ranking.result_sql}"
    end

    def include_metric?(name)
      question.metrics.include?(name)
    end

    def compare_scales?
      return false if question.individual? || (question.dimension == 'year' && question.rank_within == 'overall')

      include_metric?('score') && selected_countries.size > 1
    end

    # Keep activity counts independent of cross-country score comparability.
    # Demographic reports use only comparable rows before disclosure checks.
    def separate_score?
      compare_scales? && question.breakdown == 'none' && question.metrics.many?
    end

    private

    def marks
      relation = Grade.joins(lesson: { group: { chapter: :organization } }).joins(:student, :skill, :grade_descriptor)
                      .joins('JOIN subjects ON subjects.id = lessons.subject_id')
                      .where(grades: { deleted_at: nil }, skills: { deleted_at: nil }, grade_descriptors: { deleted_at: nil })
      relation = relation.where('LOWER(BTRIM(skills.skill_name)) IN (?)', question.skill_names) if question.skill_names.any?
      select_marks(scope.apply(relation))
    end

    def select_marks(relation)
      relation = relation.select('grades.mark', 'lessons.date', 'lessons.group_id')
      relation = relation.select('lessons.subject_id', 'grades.id AS grade_id') if include_metric?('growth')
      relation = relation.select('skills.id AS skill_id') if include_metric?('growth') || compare_scales?
      relation = relation.select('LOWER(BTRIM(subjects.subject_name)) AS normalized_subject') if compare_scales?
      relation = relation.select('students.dob', 'students.gender::text AS gender') if question.breakdown != 'none'
      relation
    end

    def source_sql
      return student_lessons_sql if question.individual? && !include_metric?('growth')

      ["raw AS (#{marks.where(ENROLLED).to_sql})", (scale_sql if compare_scales?), facts_sql].compact.join(",\n")
    end

    # Collapse skill marks before enrollment checks on broad student rankings.
    def student_lessons_sql
      <<~SQL
        lessons_scored AS MATERIALIZED (
          SELECT #{KEYS}, student_id, lesson_id, group_id, date, SUM(mark) AS mark_sum, COUNT(*) AS mark_count
          FROM (#{marks.to_sql}) raw GROUP BY #{KEYS}, student_id, lesson_id, group_id, date
        ), facts AS (
          SELECT * FROM lessons_scored f WHERE EXISTS (
            SELECT 1 FROM enrollments e WHERE e.student_id = f.student_id AND e.group_id = f.group_id
            AND e.active_since <= f.date AND (e.inactive_since IS NULL OR e.inactive_since >= f.date)
          )
        )
      SQL
    end

    def facts_sql
      return 'facts AS (SELECT raw.*, mark AS mark_sum, 1 AS mark_count FROM raw)' unless compare_scales?

      <<~SQL
        facts AS (
          SELECT raw.*, mark AS mark_sum, 1 AS mark_count, comparable
          FROM raw JOIN scales USING (skill_id)
          #{'LEFT' if separate_score?} JOIN shared_scales USING (normalized_subject, normalized_skill, scale)
        )
      SQL
    end

    def scale_sql
      <<~SQL
        scales AS (
          SELECT skills.id AS skill_id, LOWER(BTRIM(skills.skill_name)) AS normalized_skill,
            ARRAY_AGG(DISTINCT grade_descriptors.mark ORDER BY grade_descriptors.mark) AS scale
          FROM skills JOIN grade_descriptors ON grade_descriptors.skill_id = skills.id
          WHERE skills.id IN (SELECT DISTINCT skill_id FROM raw) AND grade_descriptors.deleted_at IS NULL
          GROUP BY skills.id
        ), shared_scales AS (
          SELECT normalized_subject, normalized_skill, scale, TRUE AS comparable
          FROM (SELECT DISTINCT country, normalized_subject, skill_id FROM raw) available JOIN scales USING (skill_id)
          GROUP BY normalized_subject, normalized_skill, scale
          HAVING COUNT(DISTINCT available.country) = #{selected_countries.length}
        )
      SQL
    end

    def attendance_sql
      return unless include_metric?('attendance')

      eligible = Lesson.joins(:subject, group: { chapter: :organization })
                       .joins('JOIN enrollments e ON e.group_id = lessons.group_id AND e.active_since <= lessons.date
                               AND (e.inactive_since IS NULL OR e.inactive_since >= lessons.date)
                               JOIN students ON students.id = e.student_id')
      <<~SQL
        opportunities AS (
          SELECT #{KEYS}, COUNT(*) AS possible
          FROM (#{scope.apply(eligible).distinct.to_sql}) enrolled GROUP BY #{KEYS}
        )
      SQL
    end
  end
end
