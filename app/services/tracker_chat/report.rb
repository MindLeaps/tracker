require 'csv'

module TrackerChat
  class Report
    MIN_STUDENTS = 5
    LABELS = {
      cohorts: ['Cohorts with the most improvement', 'Average change (points)'],
      trend: ['Student improvement over time', 'Average change (points)'],
      skills: ['Skill improvement', 'Average change (points)'],
      country_growth: ['Improvement by country', 'Average change (points)'],
      compare: ['Average performance', 'Average score'],
      student_ranking: ['Student rankings by organization', 'Average score']
    }.freeze
    ENROLLED = <<~SQL.squish.freeze
      EXISTS (SELECT 1 FROM enrollments WHERE enrollments.student_id = grades.student_id
        AND enrollments.group_id = lessons.group_id AND enrollments.active_since <= lessons.date
        AND (enrollments.inactive_since IS NULL OR enrollments.inactive_since >= lessons.date))
    SQL

    attr_reader :question, :rows, :year, :subject

    def initialize(question:, organizations:, year: nil, subject: nil, student_scope: nil)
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
      @year ||= Question.report_year(year) if @question.start_date.nil? && year.present?
      requested_subject = @question.subject || subject.presence
      @subject = self.class.subjects(@organizations).find { |name| name.squish.casecmp?(requested_subject.to_s.squish) } if requested_subject
      raise Question::Unsupported, 'The requested subject is unavailable. Check its name and your organization access.' if requested_subject && @subject.nil?

      @rows = run_query
    end

    def self.subjects(organizations)
      Subject.where(organization_id: organizations.select(:id), deleted_at: nil).distinct.order(:subject_name).pluck(:subject_name)
    end

    def comparison?
      question.kind == :compare
    end

    def title
      return "Average performance by #{question.dimension}" if comparison?
      return 'Cohort improvement' if question.kind == :cohorts

      LABELS.fetch(question.kind).first
    end

    def metric
      LABELS.fetch(question.kind).last
    end

    def chart_rows
      comparison? ? rows.select { |row| row['age_band'].nil? && row['gender'].nil? } : rows
    end

    def row_label(row)
      return 'a report row' unless row

      [row['label'], row['country']&.titleize.presence, row['age_band'], row['gender']&.humanize].compact.join(' · ')
    end

    def local_summary
      return if chart_rows.empty?

      if question.individual?
        organization_count = rows.pluck('organization').uniq.size
        return "Ranked #{rows.size} #{'student'.pluralize(rows.size)} in #{organization_count} #{'organization'.pluralize(organization_count)} using recorded assessment marks."
      end

      if question.kind == :trend && question.sort == 'chronological'
        return chart_rows.group_by { |row| row['country'] }.map do |country, years|
          first, latest = years.minmax_by { |row| row['label'].to_i }
          prefix = country.present? ? "#{country.titleize}: " : ''
          first_result = "#{format('%.2f', first['value'])} points in #{first['label']}"
          next "#{prefix}Average change was #{first_result}." if first == latest

          "#{prefix}Average change was #{first_result} and #{format('%.2f', latest['value'])} points in #{latest['label']}."
        end.join(' ')
      end

      leaders = comparison? ? chart_rows.select { |row| row['rank'] == 1 } : chart_rows.first(1)
      leaders.map { |row| "#{row_label(row)}: #{format('%.2f', row['value'])} (#{metric.downcase})." }.join(' ')
    end

    def csv
      raise Question::Unsupported, 'Student rankings are displayed within Tracker.' if question.individual?

      fields = comparison? ? %w[country label rank age_band gender value student_count] : %w[country label value student_count]
      headings = comparison? ? ['Country', question.dimension.capitalize, 'Rank', 'Age band', 'Gender'] : ['Country', 'Report row']
      CSV.generate do |output|
        output << headings + [metric, 'Students assessed']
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
      return Arel.sql('NULL::text AS country') if @countries.empty?

      names = Arel::Nodes::Case.new(Organization.arel_table[:id])
      @countries.each { |id, country| names.when(id).then(country) }
      names.else(nil).as('country')
    end

    def run_query
      Grade.connection_pool.with_connection do |connection|
        connection.transaction(requires_new: true) do
          if question.individual? || (!comparison? && subject.blank? && (period.end - period.begin) > 366)
            connection.execute("SET LOCAL statement_timeout = '40s'")
            connection.execute("SET LOCAL work_mem = '32MB'")
            connection.execute('SET LOCAL enable_nestloop = off')
          else
            connection.execute("SET LOCAL statement_timeout = '25s'")
            connection.execute("SET LOCAL work_mem = '24MB'")
          end
          query = if question.individual?
                    student_ranking_sql
                  elsif comparison?
                    comparison_sql(connection.quote(period.end))
                  else
                    growth_sql
                  end
          connection.select_all(query, 'Tracker chat report').to_a
        end
      end
    rescue ActiveRecord::QueryCanceled
      raise Question::Unsupported, 'The report took too long to calculate.'
    end

    def period
      return question.start_date..[question.end_date, Date.current].min if question.start_date
      return Date.new(2000, 1, 1)..Date.current unless year

      Date.new(year, 1, 1)..[Date.new(year, 12, 31), Date.current].min
    end

    def marks
      result = Grade.joins(lesson: { group: { chapter: :organization } }).joins(:student, :skill, :grade_descriptor)
                    .joins('JOIN subjects ON subjects.id = lessons.subject_id')
                    .where(organizations: { id: @organizations.select(:id), deleted_at: nil })
                    .where(lessons: { date: period, deleted_at: nil }, groups: { deleted_at: nil }, chapters: { deleted_at: nil })
                    .where(students: { deleted_at: nil }, subjects: { deleted_at: nil }, skills: { deleted_at: nil },
                           grade_descriptors: { deleted_at: nil })
                    .where(grades: { deleted_at: nil })
                    .where('students.organization_id = organizations.id AND subjects.organization_id = organizations.id')
      countries = selected_countries
      if countries.any?
        ids = @countries.filter_map { |id, country| id if countries.include?(country) }
        result = result.where(organizations: { id: ids })
      end
      result = result.where('LOWER(BTRIM(subjects.subject_name)) = ?', subject.strip.downcase) if subject
      result = result.where('LOWER(BTRIM(groups.group_name)) IN (?)', question.group_names) if question.group_names.any?
      result = result.where('LOWER(BTRIM(skills.skill_name)) IN (?)', question.skill_names) if question.skill_names.any?
      if question.individual?
        return result.where(students: { id: @student_scope.select(:id) }).select(country_column, 'organizations.id AS organization_id',
                                                                          'grades.student_id', 'lessons.group_id', 'lessons.date', 'grades.mark')
      end

      result.where(ENROLLED).select(country_column, 'groups.id AS group_id', 'groups.group_name', 'chapters.chapter_name',
                    'grades.student_id', 'students.dob', 'students.gender::text AS gender', 'lessons.date',
                    'lessons.subject_id', 'LOWER(BTRIM(subjects.subject_name)) AS normalized_subject',
                    'skills.id AS skill_id', 'skills.skill_name', 'grades.id AS grade_id', 'grades.mark')
    end

    def selected_countries
      return question.countries if question.countries.any?

      comparison? ? @countries.values.uniq : []
    end

    def student_ranking_sql
      direction = question.sort == 'ascending' ? 'ASC' : 'DESC'
      <<~SQL
        WITH marks AS (#{marks.to_sql}), lesson_scores AS MATERIALIZED (
          SELECT organization_id, country, student_id, group_id, date, SUM(mark) AS mark_sum, COUNT(*) AS assessment_count
          FROM marks GROUP BY organization_id, country, student_id, group_id, date
        ), student_scores AS (
          SELECT organization_id, country, student_id,
            SUM(mark_sum)::numeric / SUM(assessment_count) AS score, SUM(assessment_count)::bigint AS assessment_count
          FROM lesson_scores
          WHERE EXISTS (SELECT 1 FROM enrollments
            WHERE enrollments.student_id = lesson_scores.student_id AND enrollments.group_id = lesson_scores.group_id
              AND enrollments.active_since <= lesson_scores.date
              AND (enrollments.inactive_since IS NULL OR enrollments.inactive_since >= lesson_scores.date))
          GROUP BY organization_id, country, student_id
        ), ranked AS (
          SELECT *, ROW_NUMBER() OVER (PARTITION BY organization_id ORDER BY score #{direction}, assessment_count DESC, student_id) AS rank
          FROM student_scores
        )
        SELECT organizations.organization_name AS organization, ranked.country, ranked.student_id,
          students.last_name || ', ' || students.first_name AS label,
          ranked.rank, ROUND(ranked.score, 2) AS value, ranked.assessment_count
        FROM ranked
        JOIN organizations ON organizations.id = ranked.organization_id AND organizations.deleted_at IS NULL
        JOIN students ON students.id = ranked.student_id AND students.organization_id = ranked.organization_id AND students.deleted_at IS NULL
        WHERE ranked.rank <= #{question.limit}
        ORDER BY organization, ranked.rank, ranked.student_id
      SQL
    end

    def growth_sql
      period_key = question.kind == :trend ? 'EXTRACT(YEAR FROM date)::int' : '0'
      country, entity, label = case question.kind
                                     when :cohorts
                                       ['country', 'group_id', "group_name || ' (' || chapter_name || ')'"]
                                     when :skills
                                       ['country', 'skill_id', 'skill_name']
                                     when :trend
                                       ['country', 'report_period', 'report_period::text']
                                     when :country_growth
                                       ['country', '0::bigint', "COALESCE(country, 'Country not recorded')"]
                                     end
      order = case question.sort
              when 'chronological' then 'label ASC, country'
              when 'ascending' then 'value ASC, country, label'
              else 'value DESC, country, label'
              end
      results = if question.kind == :trend && question.sort == 'chronological'
                  <<~SQL.squish
                    SELECT country, label, value, student_count FROM (
                      SELECT *, ROW_NUMBER() OVER (PARTITION BY country ORDER BY label) AS row_number FROM aggregates
                    ) ranked WHERE row_number <= #{question.limit} ORDER BY #{order}
                  SQL
                else
                  "SELECT * FROM aggregates ORDER BY #{order} LIMIT #{question.limit}"
                end
      # Array ordering finds the first and last marks in one grouped scan. Use the newest grade for same-day ties.
      <<~SQL
        WITH marks AS (#{marks.to_sql}),
        paired AS (
          SELECT country, group_id, group_name, chapter_name, student_id, subject_id, skill_id, skill_name,
            #{period_key} AS report_period,
            (MAX(ARRAY[date - DATE '2000-01-01', grade_id, mark]))[3] -
              (MIN(ARRAY[date - DATE '2000-01-01', -grade_id, mark]))[3] AS change
          FROM marks GROUP BY country, group_id, group_name, chapter_name, student_id, subject_id, skill_id, skill_name, report_period
          HAVING MIN(date) < MAX(date)
        ), student_changes AS (
          SELECT #{country} AS country, #{entity} AS entity, #{label} AS label, student_id, AVG(change) AS change
          FROM paired GROUP BY 1, 2, 3, 4
        ), aggregates AS (
          SELECT country, label, ROUND(AVG(change), 2) AS value, COUNT(*) AS student_count
          FROM student_changes GROUP BY country, entity, label HAVING COUNT(*) >= #{MIN_STUDENTS}
        )
        #{results}
      SQL
    end

    def comparison_sql(as_of)
      entity, label = case question.dimension
                      when 'country' then ['0::bigint', "COALESCE(country, 'Country not recorded')"]
                      when 'skill' then ['marks.skill_id', 'marks.skill_name']
                      when 'year' then ['EXTRACT(YEAR FROM date)::bigint', 'EXTRACT(YEAR FROM date)::int::text']
                      else ['group_id', "group_name || ' (' || chapter_name || ')'"]
                      end
      partitions = question.dimension == 'country' ? '' : 'PARTITION BY country '
      ranking = case question.sort
                when 'chronological' then 'label ASC, country, entity'
                when 'ascending' then 'AVG(score) ASC, label, country, entity'
                else 'AVG(score) DESC, label, country, entity'
                end
      match_count = selected_countries.length
      scale_filter = match_count > 1 ? "HAVING COUNT(DISTINCT available.country) = #{match_count}" : ''
      age_band = if %w[age age_gender].include?(question.breakdown)
                   <<~SQL.squish
                     CASE WHEN dob IS NULL OR dob > #{as_of} THEN 'Unknown'
                          WHEN DATE_PART('year', AGE(#{as_of}::date, dob)) < 10 THEN 'Under 10'
                          WHEN DATE_PART('year', AGE(#{as_of}::date, dob)) < 13 THEN '10–12'
                          WHEN DATE_PART('year', AGE(#{as_of}::date, dob)) < 16 THEN '13–15'
                          WHEN DATE_PART('year', AGE(#{as_of}::date, dob)) < 18 THEN '16–17'
                          ELSE '18+' END
                   SQL
                 else
                   'NULL::text'
                 end
      gender = %w[gender age_gender].include?(question.breakdown) ? 'gender' : 'NULL::text'
      <<~SQL
        WITH marks AS (#{marks.to_sql}), scales AS (
          SELECT skills.id AS skill_id, LOWER(BTRIM(skills.skill_name)) AS normalized_skill,
            ARRAY_AGG(DISTINCT grade_descriptors.mark ORDER BY grade_descriptors.mark) AS scale
          FROM skills JOIN grade_descriptors ON grade_descriptors.skill_id = skills.id
          WHERE skills.id IN (SELECT DISTINCT skill_id FROM marks) AND grade_descriptors.deleted_at IS NULL
          GROUP BY skills.id
        ), shared_scales AS (
          SELECT normalized_subject, scales.normalized_skill, scales.scale
          FROM (SELECT DISTINCT country, normalized_subject, skill_id FROM marks) available JOIN scales USING (skill_id)
          GROUP BY normalized_subject, scales.normalized_skill, scales.scale #{scale_filter}
        ), student_scores AS (
          SELECT COALESCE(country, 'country not recorded') AS country, #{entity} AS entity, #{label} AS label, student_id, #{gender} AS gender,
            #{age_band} AS age_band,
            AVG(mark) AS score
          FROM marks JOIN scales USING (skill_id) JOIN shared_scales USING (normalized_subject, normalized_skill, scale)
          GROUP BY 1, 2, 3, 4, 5, 6
        ), totals AS (
          SELECT country, entity, label, AVG(score) AS average, COUNT(*) AS student_count,
            ROW_NUMBER() OVER (#{partitions}ORDER BY #{ranking}) AS rank
          FROM student_scores GROUP BY country, entity, label HAVING COUNT(*) >= #{MIN_STUDENTS}
        ), breakdowns AS (
          SELECT country, entity, label, age_band, gender, AVG(score) AS average, COUNT(*) AS student_count
          FROM student_scores JOIN totals USING (country, entity, label)
          WHERE rank <= #{question.limit} AND (age_band IS NOT NULL OR gender IS NOT NULL)
          GROUP BY country, entity, label, age_band, gender
        ), breakdown_coverage AS (
          SELECT breakdowns.*,
            COUNT(*) FILTER (WHERE student_count < #{MIN_STUDENTS}) OVER by_group AS small_cells,
            SUM(student_count) FILTER (WHERE student_count < #{MIN_STUDENTS}) OVER by_group AS small_cell_students,
            ROW_NUMBER() OVER (PARTITION BY country, entity, label ORDER BY student_count, age_band, gender) AS size_rank
          FROM breakdowns WINDOW by_group AS (PARTITION BY country, entity, label)
        )
        SELECT * FROM (
          SELECT country, label, rank, NULL::text AS age_band, NULL::text AS gender, ROUND(average, 2) AS value, student_count
          FROM totals WHERE rank <= #{question.limit}
          UNION ALL
          SELECT country, label, rank, age_band, gender, ROUND(coverage.average, 2), coverage.student_count
          FROM breakdown_coverage coverage JOIN totals USING (country, entity, label)
          WHERE coverage.student_count >= #{MIN_STUDENTS} AND (
            coverage.small_cells = 0
            OR (coverage.small_cells >= 2 AND coverage.small_cell_students >= #{MIN_STUDENTS})
            OR coverage.size_rank > coverage.small_cells + 1
          )
        ) report ORDER BY #{question.dimension == 'country' ? 'rank, country' : 'country, rank'}, age_band NULLS FIRST, gender NULLS FIRST
      SQL
    end
  end
end
