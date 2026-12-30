module TrackerChat
  class ReportMeasures
    MIN_STUDENTS = 5
    KEYS = ReportQuery::KEYS

    delegate :question, :include_metric?, :separate_score?, :connection, :period, to: :@query

    def initialize(query)
      @query = query
    end

    def growth_sql
      return unless include_metric?('growth')

      <<~SQL
        pairs AS (
          SELECT #{KEYS}, student_id, group_id, subject_id, skill_id,
            (MAX(ARRAY[date - DATE '2000-01-01', grade_id, mark]))[3] -
            (MIN(ARRAY[date - DATE '2000-01-01', -grade_id, mark]))[3] AS change
          FROM facts GROUP BY #{KEYS}, student_id, group_id, subject_id, skill_id
          HAVING MIN(date) < MAX(date)
        ), changes AS (
          SELECT #{KEYS}, student_id, AVG(change) AS growth FROM pairs GROUP BY #{KEYS}, student_id
        )
      SQL
    end

    def lesson_counts_sql
      return unless include_metric?('lessons') && !question.individual?

      "lesson_counts AS (SELECT #{KEYS}, COUNT(DISTINCT lesson_id) AS lessons FROM facts GROUP BY #{KEYS})"
    end

    def age_sql(as_of)
      return 'NULL::text' unless %w[age age_gender].include?(question.breakdown)

      <<~SQL.squish
        CASE WHEN dob IS NULL OR dob > #{as_of} THEN 'Unknown'
          WHEN DATE_PART('year', AGE(#{as_of}::date, dob)) < 10 THEN 'Under 10'
          WHEN DATE_PART('year', AGE(#{as_of}::date, dob)) < 13 THEN '10–12'
          WHEN DATE_PART('year', AGE(#{as_of}::date, dob)) < 16 THEN '13–15'
          WHEN DATE_PART('year', AGE(#{as_of}::date, dob)) < 18 THEN '16–17'
          ELSE '18+' END
      SQL
    end

    def student_metrics_sql
      return 'people AS (SELECT *, NULL::text AS age_band, NULL::text AS gender FROM changes)' if question.metrics == ['growth']

      score = separate_score? ? 'AVG(mark) FILTER (WHERE comparable)' : 'SUM(mark_sum)::numeric / SUM(mark_count)'
      gender = %w[gender age_gender].include?(question.breakdown) ? 'gender' : 'NULL::text'
      lessons = graded_lessons
      <<~SQL
        people AS (
          SELECT #{KEYS}, student_id, #{age_sql(connection.quote(period.end))} AS age_band, #{gender} AS gender,
            #{score} AS score, SUM(mark_count)::bigint AS marks
            #{", #{lessons} AS graded" if lessons}
            #{', MAX(growth) AS growth' if include_metric?('growth')}
          FROM facts #{'LEFT JOIN changes USING (country, bucket, entity, student_id)' if include_metric?('growth')}
          GROUP BY 1, 2, 3, 4, 5, 6
        )
      SQL
    end

    def graded_lessons
      return 'COUNT(*)' if question.individual? && !include_metric?('growth')
      return unless include_metric?('attendance') || question.individual?

      'COUNT(DISTINCT lesson_id)'
    end

    def aggregate_fields
      fields = []
      fields << 'AVG(score) AS score' if include_metric?('score')
      fields << 'AVG(growth) AS growth' if include_metric?('growth')
      fields << 'SUM(marks)::bigint AS marks' if include_metric?('marks')
      fields << 'SUM(graded) AS graded' if include_metric?('attendance')
      fields << 'COUNT(*) AS students'
      fields.join(', ')
    end

    def aggregate_sql
      return if question.individual?

      minimums = []
      minimums << "COUNT(growth) >= #{MIN_STUDENTS}" if include_metric?('growth')
      minimums << "COUNT(score) >= #{MIN_STUDENTS}" if separate_score?
      rollup = question.breakdown == 'none' ? 'age_band, gender' : 'GROUPING SETS ((), (age_band, gender))'
      <<~SQL
        totals AS (
          SELECT #{KEYS}, age_band, gender, #{aggregate_fields}
          FROM people GROUP BY #{KEYS}, #{rollup}
          #{"HAVING #{minimums.join(' AND ')}" if minimums.any?}
        )
      SQL
    end

    # Suppress small cells and a complementary cell before applying any requested
    # demographic filter, so a filtered query cannot reveal a withheld breakdown.
    def published_sql
      "published AS (#{visible_rows})"
    end

    def visible_rows
      return 'SELECT * FROM people' if question.individual?
      return "SELECT * FROM totals WHERE students >= #{MIN_STUDENTS}" if question.breakdown == 'none'

      <<~SQL
        SELECT * FROM (
          SELECT *, COUNT(*) FILTER (WHERE students < #{MIN_STUDENTS}) OVER by_group AS small_cells,
            SUM(students) FILTER (WHERE students < #{MIN_STUDENTS}) OVER by_group AS small_students,
            ROW_NUMBER() OVER (PARTITION BY #{KEYS} ORDER BY students, age_band, gender) AS size_rank
          FROM totals WINDOW by_group AS (PARTITION BY #{KEYS})
        ) covered WHERE students >= #{MIN_STUDENTS} AND (
          (age_band IS NULL AND gender IS NULL) OR small_cells = 0
          OR (small_cells >= 2 AND small_students >= #{MIN_STUDENTS}) OR size_rank > small_cells + 1
        )
      SQL
    end
  end
end
