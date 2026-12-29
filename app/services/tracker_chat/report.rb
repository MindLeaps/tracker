require 'csv'

module TrackerChat
  class Report
    MIN_STUDENTS = 5
    ENROLLED = <<~SQL.squish.freeze
      EXISTS (SELECT 1 FROM enrollments WHERE enrollments.student_id = grades.student_id
        AND enrollments.group_id = lessons.group_id AND enrollments.active_since <= lessons.date
        AND (enrollments.inactive_since IS NULL OR enrollments.inactive_since >= lessons.date))
    SQL

    attr_reader :question, :rows, :year, :subject

    def initialize(question:, organizations:, student_scope: nil)
      @question = question
      @organizations = organizations
      @student_scope = student_scope
      if question.individual? && @student_scope.nil?
        raise Question::Unsupported, 'Student rankings require authorized access to student records.'
      end
      apply_organization_filter!
      @countries = organization_countries
      if (@question.countries - @countries.values).any?
        raise Question::Unsupported, 'This report is unavailable for one or more requested countries.'
      end

      @year = @question.year
      requested_subject = @question.subject
      @subject = self.class.subjects(@organizations).find { |name| name.squish.casecmp?(requested_subject.to_s.squish) } if requested_subject
      raise Question::Unsupported, 'The requested subject is unavailable. Check its name and your organization access.' if requested_subject && @subject.nil?

      @rows = run_query
    end

    def self.subjects(organizations)
      Subject.where(organization_id: organizations.select(:id), deleted_at: nil).distinct.order(:subject_name).pluck(:subject_name)
    end

    def title
      within = question.rank_within == 'overall' ? '' : " by #{question.rank_within}"
      return "Student rankings#{within}" if question.individual?

      "#{metric} by #{question.dimension}"
    end

    def metric
      Question::METRIC_LABELS.fetch(question.metric)
    end

    def row_label(row)
      label = question.dimension == 'country' ? row['label'].titleize : row['label']
      [label, row['partition_label'], row['country']&.titleize.presence, row['age_band'], row['gender']&.humanize].compact.uniq.join(' · ')
    end

    def csv
      raise Question::Unsupported, 'Student rankings are displayed within Tracker.' if question.individual?

      fields = %w[country partition_label label rank age_band gender] + question.display_metrics.map { |name| Question::FIELDS.fetch(name) }
      headings = ['Country', 'Ranking within', question.dimension.capitalize, 'Rank', 'Age band', 'Gender']
      CSV.generate do |output|
        output << headings + question.display_metrics.map { |name| Question::METRIC_LABELS.fetch(name) }
        rows.each { |row| output << row.values_at(*fields).map { |value| csv_cell(value) } }
      end
    end

    private

    def apply_organization_filter!
      return if question.organization_names.empty?

      matches = @organizations.pluck(:id, :organization_name).select do |_, name|
        question.organization_names.include?(name.squish.downcase)
      end
      if (question.organization_names - matches.map { |_, name| name.squish.downcase }).any?
        raise Question::Unsupported, 'This report is unavailable for one or more requested organizations.'
      end

      @organizations = @organizations.where(id: matches.map(&:first))
    end

    def csv_cell(value)
      return value.to_s('F') if value.is_a?(BigDecimal)
      return value unless value.is_a?(String) && value.match?(/\A[\t\r\n]|\A[[:space:]]*[=+\-@＝＋－＠]/)

      "'#{value}"
    end

    def organization_countries
      overrides = JSON.parse(ENV.fetch('TRACKER_CHAT_LEGACY_COUNTRIES', '{}'))
      raise Question::Unsupported, 'The organization country mapping is invalid.' unless overrides.is_a?(Hash)

      iso_countries = I18nData.countries
      @organizations.pluck(:id, :mlid, :country, :country_code).each_with_object({}) do |(id, mlid, country, code), map|
        name = country.presence || iso_countries[code.to_s.upcase] || iso_countries[overrides[mlid].to_s.upcase]
        map[id] = name.squish.downcase if name.present?
      end
    rescue JSON::ParserError
      raise Question::Unsupported, 'The organization country mapping is invalid.'
    end

    def country_column
      return Arel.sql("''::text AS country") if @countries.empty? || (question.dimension == 'year' && question.rank_within == 'overall')

      names = Arel::Nodes::Case.new(Organization.arel_table[:id])
      @countries.each { |id, country| names.when(id).then(country) }
      names.else('').as('country')
    end

    # All identifiers and expressions are application constants. User-supplied names
    # and dates enter through Active Record predicates, never SQL fragments.
    ENTITY = {
      'country' => '0', 'organization' => 'organizations.id', 'chapter' => 'chapters.id',
      'group' => 'groups.id', 'year' => 'EXTRACT(YEAR FROM lessons.date)::int',
      'skill' => 'skills.id', 'student' => 'students.id'
    }.freeze
    KEYS = 'country, bucket, entity'.freeze
    MAX_ROWS = 500

    def run_query
      Grade.connection_pool.with_connection do |connection|
        connection.transaction(requires_new: true) do
          connection.execute("SET LOCAL statement_timeout = '40s'")
          connection.execute("SET LOCAL work_mem = '32MB'")
          connection.execute('SET LOCAL enable_nestloop = off') if subject.blank? && (period.end - period.begin) > 366
          result = connection.select_all(report_sql(connection), 'Tracker chat report').to_a
          raise Question::Unsupported, 'Too many results. Narrow the dates or organizations.' if result.size > MAX_ROWS

          result
        end
      end
    rescue ActiveRecord::QueryCanceled
      raise Question::Unsupported, 'The report took too long. Try a shorter date range.'
    end

    def period
      return question.start_date..[question.end_date, Date.current].min if question.start_date
      return Date.new(2000, 1, 1)..Date.current unless year

      Date.new(year, 1, 1)..[Date.new(year, 12, 31), Date.current].min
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

    def selected_countries
      return question.countries if question.countries.any?
      return @countries.values.uniq if [question.dimension, question.rank_within].include?('country')

      []
    end

    def scope_lessons(relation)
      relation = relation.where(organizations: { id: @organizations.select(:id), deleted_at: nil })
                         .where(lessons: { date: period, deleted_at: nil }, groups: { deleted_at: nil }, chapters: { deleted_at: nil })
                         .where(students: { deleted_at: nil }, subjects: { deleted_at: nil })
                         .where('students.organization_id = organizations.id AND subjects.organization_id = organizations.id')
      if question.countries.any? || [question.dimension, question.rank_within].include?('country')
        ids = @countries.filter_map { |id, country| id if selected_countries.include?(country) }
        relation = relation.where(organizations: { id: ids })
      end
      relation = relation.where(students: { id: @student_scope.select(:id) }) if question.individual?
      relation = relation.where('LOWER(BTRIM(subjects.subject_name)) = ?', subject.strip.downcase) if subject
      relation = relation.where('LOWER(BTRIM(chapters.chapter_name)) IN (?)', question.chapter_names) if question.chapter_names.any?
      relation = relation.where('LOWER(BTRIM(groups.group_name)) IN (?)', question.group_names) if question.group_names.any?
      bucket = ENTITY.fetch(question.rank_within, '0')
      relation.select(country_column, "#{bucket} AS bucket", "#{ENTITY.fetch(question.dimension)} AS entity",
                      'students.id AS student_id', 'lessons.id AS lesson_id')
    end

    def marks
      relation = Grade.joins(lesson: { group: { chapter: :organization } }).joins(:student, :skill, :grade_descriptor)
                      .joins('JOIN subjects ON subjects.id = lessons.subject_id')
                      .where(grades: { deleted_at: nil }, skills: { deleted_at: nil }, grade_descriptors: { deleted_at: nil })
      relation = relation.where('LOWER(BTRIM(skills.skill_name)) IN (?)', question.skill_names) if question.skill_names.any?
      relation = scope_lessons(relation).select('grades.mark', 'lessons.date', 'lessons.group_id')
      if include_metric?('growth')
        relation = relation.select('lessons.subject_id', 'grades.id AS grade_id', 'skills.id AS skill_id')
      elsif compare_scales?
        relation = relation.select('skills.id AS skill_id')
      end
      relation = relation.select('LOWER(BTRIM(subjects.subject_name)) AS normalized_subject') if compare_scales?
      if question.breakdown != 'none'
        relation = relation.select('students.dob', 'students.gender::text AS gender')
      end
      relation
    end

    def report_sql(connection)
      parts = []
      # Collapse skill marks before enrollment checks on broad student rankings.
      if question.individual? && !include_metric?('growth')
        parts << "lessons_scored AS MATERIALIZED (
          SELECT #{KEYS}, student_id, lesson_id, group_id, date, SUM(mark) AS mark_sum, COUNT(*) AS mark_count
          FROM (#{marks.to_sql}) raw GROUP BY #{KEYS}, student_id, lesson_id, group_id, date)"
        parts << "facts AS (SELECT * FROM lessons_scored f WHERE EXISTS (
          SELECT 1 FROM enrollments e WHERE e.student_id = f.student_id AND e.group_id = f.group_id
          AND e.active_since <= f.date AND (e.inactive_since IS NULL OR e.inactive_since >= f.date)))"
      else
        parts << "raw AS (#{marks.where(ENROLLED).to_sql})"
        parts << scale_sql if compare_scales?
        parts << facts_sql
      end
      parts << growth_sql if include_metric?('growth')
      parts << attendance_sql if include_metric?('attendance')
      parts << lesson_counts_sql if include_metric?('lessons') && !question.individual?
      parts << student_metrics_sql(connection)
      parts << aggregate_sql unless question.individual?
      parts << ranking_sql(connection)
      "WITH #{parts.join(",\n")} #{result_sql(connection)}"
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

    def growth_sql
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

    def attendance_sql
      eligible = Lesson.joins(:subject, group: { chapter: :organization })
                       .joins('JOIN enrollments e ON e.group_id = lessons.group_id AND e.active_since <= lessons.date
                               AND (e.inactive_since IS NULL OR e.inactive_since >= lessons.date)
                               JOIN students ON students.id = e.student_id')
      <<~SQL
        opportunities AS (
          SELECT #{KEYS}, COUNT(*) AS possible
          FROM (#{scope_lessons(eligible).distinct.to_sql}) enrolled GROUP BY #{KEYS}
        )
      SQL
    end

    def lesson_counts_sql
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

    def student_metrics_sql(connection)
      return "people AS (SELECT *, NULL::text AS age_band, NULL::text AS gender FROM changes)" if question.metrics == ['growth']

      score = separate_score? ? 'AVG(mark) FILTER (WHERE comparable)' : 'SUM(mark_sum)::numeric / SUM(mark_count)'
      gender = %w[gender age_gender].include?(question.breakdown) ? 'gender' : 'NULL::text'
      lessons = if question.individual? && !include_metric?('growth')
                  'COUNT(*)'
                elsif include_metric?('attendance') || question.individual?
                  'COUNT(DISTINCT lesson_id)'
                end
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

    def aggregate_sql
      fields = []
      fields << 'AVG(score) AS score' if include_metric?('score')
      fields << 'AVG(growth) AS growth' if include_metric?('growth')
      fields << 'SUM(marks)::bigint AS marks' if include_metric?('marks')
      fields << 'SUM(graded) AS graded' if include_metric?('attendance')
      fields << 'COUNT(*) AS students'
      minimums = []
      minimums << "COUNT(growth) >= #{MIN_STUDENTS}" if include_metric?('growth')
      minimums << "COUNT(score) >= #{MIN_STUDENTS}" if separate_score?
      rollup = question.breakdown == 'none' ? 'age_band, gender' : 'GROUPING SETS ((), (age_band, gender))'
      <<~SQL
        totals AS (
          SELECT #{KEYS}, age_band, gender, #{fields.join(', ')}
          FROM people GROUP BY #{KEYS}, #{rollup}
          #{"HAVING #{minimums.join(' AND ')}" if minimums.any?}
        )
      SQL
    end

    # Suppress small cells and a complementary cell before applying any requested
    # demographic filter, so a filtered query cannot reveal a withheld breakdown.
    def published_sql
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

    def ranking_sql(connection)
      joins = []
      fields = ['published.*']
      if include_metric?('attendance')
        joins << "JOIN opportunities USING (#{KEYS})"
        fields << '100.0 * graded / possible AS attendance'
      end
      if include_metric?('lessons')
        if question.individual?
          fields << 'graded AS lessons'
        else
          joins << "JOIN lesson_counts USING (#{KEYS})"
          fields << 'lesson_counts.lessons'
        end
      end
      filters = []
      filters << "age_band = #{connection.quote(question.age_band)}" if question.age_band
      filters << "gender = #{connection.quote(question.gender)}" if question.gender
      filters << 'age_band IS NULL AND gender IS NULL' if filters.empty?
      partition = case question.rank_within
                  when 'country' then 'PARTITION BY country'
                  when 'overall' then ''
                  else 'PARTITION BY bucket'
                  end
      primary = metric_column(question.metric)
      direction = question.sort == 'ascending' ? 'ASC' : 'DESC'
      order = question.sort == 'chronological' ? 'entity ASC' : "#{primary} #{direction}"
      order += ', marks DESC' if question.individual? && question.metrics != ['growth']
      <<~SQL
        published AS (#{published_sql}),
        results AS (
          SELECT #{fields.join(', ')} FROM published #{joins.join(' ')}
          #{'WHERE growth IS NOT NULL' if question.individual? && include_metric?('growth')}
        ), ranked AS (
          SELECT #{KEYS}, ROW_NUMBER() OVER (#{partition} ORDER BY #{order}, country, entity) AS rank
          FROM results WHERE #{filters.join(' AND ')}
        )
      SQL
    end

    def metric_column(name)
      Question::METRICS.find { |column| column == name } || raise(Question::Unsupported, 'Unknown metric.')
    end

    def result_sql(connection)
      joins = []
      columns = ["NULLIF(ranked.country, '') AS country", 'rank', 'age_band', 'results.gender']
      label = case question.dimension
              when 'student'
                joins << 'JOIN students s ON s.id = entity JOIN organizations org ON org.id = s.organization_id'
                columns << 's.id AS student_id' << 'org.organization_name AS organization'
                "s.last_name || ', ' || s.first_name"
              when 'country' then "COALESCE(NULLIF(ranked.country, ''), 'Country not recorded')"
              when 'year' then 'entity::text'
              when 'group'
                joins << 'JOIN groups g ON g.id = entity JOIN chapters c ON c.id = g.chapter_id'
                "g.group_name || ' (' || c.chapter_name || ')'"
              when 'chapter'
                joins << 'JOIN chapters c ON c.id = entity'
                'c.chapter_name'
              when 'organization'
                joins << 'JOIN organizations org ON org.id = entity'
                'org.organization_name'
              when 'skill'
                joins << 'JOIN skills sk ON sk.id = entity'
                'sk.skill_name'
              end
      columns << "#{label} AS label"
      case question.rank_within
      when 'organization'
        joins << 'JOIN organizations parent ON parent.id = bucket'
        columns << 'parent.organization_name AS partition_label'
      when 'chapter'
        joins << 'JOIN chapters parent ON parent.id = bucket'
        columns << 'parent.chapter_name AS partition_label'
      when 'group'
        joins << 'JOIN groups parent ON parent.id = bucket'
        columns << 'parent.group_name AS partition_label'
      end
      question.display_metrics.each do |name|
        expression = metric_column(name)
        expression = "ROUND(#{expression}, 2)" unless Question::COUNTS.include?(name)
        columns << "#{expression} AS #{Question::FIELDS.fetch(name)}"
        columns << "#{expression} AS value" if name == question.metric
      end
      filter = "WHERE rank <= #{question.limit}"
      filter += " AND age_band = #{connection.quote(question.age_band)}" if question.age_band
      filter += " AND gender = #{connection.quote(question.gender)}" if question.gender
      order = question.rank_within == 'overall' ? 'rank' : 'ranked.country, rank'
      order = 'partition_label, bucket, rank' if %w[organization chapter group].include?(question.rank_within)
      <<~SQL
        SELECT #{columns.join(', ')} FROM ranked JOIN results USING (#{KEYS})
        #{joins.join(' ')}
        #{filter} ORDER BY #{order}, age_band NULLS FIRST, results.gender NULLS FIRST LIMIT #{MAX_ROWS + 1}
      SQL
    end
  end
end
